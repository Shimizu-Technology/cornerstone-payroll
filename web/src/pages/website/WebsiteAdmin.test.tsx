// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type {
  WebsiteAdminPage, WebsiteAdminSite, WebsiteDomain, WebsiteOverview, WebsitePublishingStatus, WebsiteRelease, WebsiteSubmission,
} from '@/services/website-admin';
import { editorStateFrom, websiteDraftStamp } from '@/lib/website-admin';
import { WebsiteAdmin } from './WebsiteAdmin';

// Every name, address and domain here is fictional; domains use the reserved example.test space.

const mocks = vi.hoisted(() => ({
  website: {
    uploadMedia: vi.fn(), content: vi.fn(), updateMedia: vi.fn(), deleteMedia: vi.fn(),
    media: vi.fn(), overview: vi.fn(), saveSite: vi.fn(), savePage: vi.fn(), deletePage: vi.fn(), publishing: vi.fn(), releases: vi.fn(), publish: vi.fn(), rollback: vi.fn(),
    domains: vi.fn(), addDomain: vi.fn(), verifyDomain: vi.fn(), removeDomain: vi.fn(),
    submissions: vi.fn(), updateSubmission: vi.fn(), purgeSubmission: vi.fn(),
  },
  orgSwitches: { get: vi.fn(), update: vi.fn() },
  companySwitches: { get: vi.fn(), update: vi.fn() },
  auth: { role: 'org_admin', clientViewer: false, organizationModules: ['org.firm_ops', 'org.website'] as string[] },
  entitlesCompany: vi.fn(),
  entitlesOrganization: vi.fn(),
}));

const ApiError = vi.hoisted(() => class ApiError extends Error {
  status: number;
  data?: unknown;
  constructor(message: string, status = 422, _details?: unknown, data?: unknown) {
    super(message);
    this.status = status;
    this.data = data;
  }
});

vi.mock('@/services/api', () => ({ ApiError, default: {} }));
vi.mock('@/services/website-admin', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/website-admin')>()),
  websiteAdminApi: mocks.website,
}));
vi.mock('@/services/organization-module-switches', () => ({ organizationModuleSwitchesApi: mocks.orgSwitches, ORGANIZATION_SWITCH_REASON_MAX_LENGTH: 500 }));
vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: mocks.companySwitches }));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: { id: 3, role: mocks.auth.role, organization_id: 1, organization_modules: mocks.auth.organizationModules },
    isSuperAdmin: mocks.auth.role === 'super_admin',
    isClient: mocks.auth.role === 'client',
    isClientViewer: mocks.auth.role === 'client' && mocks.auth.clientViewer,
  }),
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationId: 1 }) }));
vi.mock('@/hooks/useEntitlements', () => ({
  useEntitlements: () => ({
    staff: mocks.auth.role === 'client' ? null : { organization_id: 1, organization_modules: mocks.auth.organizationModules },
    entitlesCompanyModule: mocks.entitlesCompany,
    entitlesOrganizationModule: mocks.entitlesOrganization,
  }),
}));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
vi.mock('@/support/grant', () => ({ supportToken: null }));

const BASE = 'sites-platform.example.test';

function site(overrides: Partial<WebsiteAdminSite> = {}): WebsiteAdminSite {
  return {
    id: 5, organization_id: 1, company_id: null, site_host_label: 'example-firm', site_host_label_locked: false,
    default_host: `example-firm.sites.${BASE}`, template_key: 'accounting_tax_firm', status: 'draft',
    branding: { display_name: 'Example Firm' }, seo_metadata: {}, published_release_id: null, first_published_at: null,
    created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...overrides,
  };
}

function pages(): WebsiteAdminPage[] {
  const base = { seo_title: null, seo_description: null, visible: true, updated_at: '2026-12-01T00:00:00Z' };
  return [
    { ...base, id: 11, page_key: 'home', title: 'Home', slug: '/', position: 0, sections: [{ id: 'hero-main', type: 'hero', heading: 'Trusted tax help', cta_label: 'Contact us', cta_url: '/contact' }] },
    { ...base, id: 12, page_key: 'about', title: 'About', slug: 'about', position: 1, sections: [{ id: 'about-body', type: 'rich_text', heading: 'About us', body: 'Who we are.' }] },
    { ...base, id: 13, page_key: 'services', title: 'Services', slug: 'services', position: 2, sections: [{ id: 'services-list', type: 'service_cards', items: [{ title: 'Tax preparation' }] }] },
    { ...base, id: 14, page_key: 'resource', title: 'Tax Resources', slug: 'resources', position: 3, sections: [{ id: 'resource-links', type: 'resource_links', items: [{ title: 'Form 2848 help', url: '/contact' }] }] },
    { ...base, id: 15, page_key: 'contact', title: 'Contact', slug: 'contact', position: 4, sections: [{ id: 'contact-form', type: 'form_embed', form_kind: 'contact' }] },
  ];
}

function domain(overrides: Partial<WebsiteDomain> = {}): WebsiteDomain {
  return {
    id: 31, hostname: 'www.example-firm.test', dns_status: 'pending', ssl_status: 'pending', verification_token: 'verify-token-123',
    claim_expires_at: '2026-12-20T00:00:00Z', verified_at: null, dangling_dns_warning_at: null, is_primary: true, ownership_proven: false, serving: false,
    verification: {
      txt_record: { type: 'TXT', name: '_site-verify.www.example-firm.test', value: 'verify-token-123' },
      routing_record: { type: 'CNAME', name: 'www.example-firm.test', value: `example-firm.sites.${BASE}`, apex_note: 'Use an ALIAS record for a root domain.' },
    },
    dangling_dns_warning: null, created_at: '2026-12-02T00:00:00Z', updated_at: '2026-12-02T00:00:00Z', ...overrides,
  };
}

function overview(overrides: Partial<WebsiteOverview> = {}): WebsiteOverview {
  return {
    scope: 'organization', organization_id: 1, company_id: null, entitled: true, permitted: true, publishing_on: true,
    custom_domain_limit: 2, sites_base_domain: BASE, site: site(), pages: pages(), domains: [domain()], releases_count: 2, ...overrides,
  };
}

function release(overrides: Partial<WebsiteRelease> = {}): WebsiteRelease {
  return {
    id: 41, version_number: 1, status: 'live', current: false, rollback_eligible: true, content_sha256: 'abcdef0123456789abcdef', file_count: 9,
    published_by_id: 3, published_at: '2026-12-03T00:00:00Z', deploy_id: 'deploy-1', deploy_url: null, notes: null, created_at: '2026-12-03T00:00:00Z', ...overrides,
  };
}

function publishingStatus(overrides: Partial<WebsitePublishingStatus> = {}): WebsitePublishingStatus {
  return {
    publishing_on: true, publisher_configured: true, publisher_unavailable_reason: null, site_status: 'published', default_host: `example-firm.sites.${BASE}`,
    portal_redirect_url: null, live_release: release({ id: 42, version_number: 2, current: true, rollback_eligible: false }), building_release: null,
    readiness_checks: [
      { key: 'website_publishing_on', label: 'Website publishing is on', status: 'passed' },
      { key: 'website_site_created', label: 'The site is set up', status: 'passed' },
    ],
    dangling_dns_warnings: [], ...overrides,
  };
}

function submission(overrides: Partial<WebsiteSubmission> = {}): WebsiteSubmission {
  return {
    id: 61, reference_uuid: '0c4b6f7e-1111-4222-8333-944455556666', form_kind: 'contact', status: 'new', submitter_name: 'Sample Visitor',
    submitter_email: 'visitor@example.test', submitter_phone: '671-555-0100',
    payload: { subject: 'Need help with a return', message: 'My number is [removed].', redacted_fields: ['message', 'phone'] },
    redacted_sensitive_patterns: true, source_hostname: `example-firm.sites.${BASE}`, submitted_at: '2026-12-05T00:00:00Z', purged_at: null, ...overrides,
  };
}

const orgSwitch = (on: boolean) => ({
  organization_id: 1, organization_name: 'Example Firm', enforcement_mode: 'enforced',
  module_switches: [{
    key: 'org.website.publishing', label: 'Website publishing', on, open_switch_id: on ? 71 : null, expected_id: on ? 71 : null, latest_id: 71,
    turned_on_at: on ? '2026-12-02T00:00:00Z' : null, turned_on_by: null, owning_module: 'org.website', entitled: true, permitted: true,
    enforcement_mode: 'enforced', second_factor_required: false, checks: {}, ready: true, activation_blocker: null, history: [],
    readiness_checks: [{ key: 'website_isolation_ready', label: 'Website data isolation is ready', status: 'passed', detail: 'Website data isolation is ready.' }],
  }],
});

let currentLocation = '';
function LocationProbe() {
  const location = useLocation();
  currentLocation = `${location.pathname}${location.search}`;
  return null;
}

function renderAt(path: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <Routes>
        <Route path="/settings/website" element={<WebsiteAdmin mode="organization" />} />
        <Route path="/companies/:companyId/website" element={<WebsiteAdmin mode="company" />} />
      </Routes>
      <LocationProbe />
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.website.media.mockResolvedValue({ media: [] });
  window.sessionStorage.clear();
  mocks.auth.role = 'org_admin';
  mocks.auth.clientViewer = false;
  mocks.auth.organizationModules = ['org.firm_ops', 'org.website'];
  mocks.entitlesCompany.mockReturnValue(true);
  mocks.entitlesOrganization.mockImplementation((key: string, organizationId: number) => organizationId === 1 && mocks.auth.organizationModules.includes(key));
  mocks.website.overview.mockResolvedValue(overview());
  mocks.website.publishing.mockResolvedValue(publishingStatus());
  mocks.website.releases.mockResolvedValue({ releases: [release({ id: 42, version_number: 2, current: true, rollback_eligible: false }), release()] });
  mocks.website.domains.mockResolvedValue({ custom_domain_limit: 2, active_claims_count: 1, domains: [domain()] });
  mocks.website.submissions.mockResolvedValue({ submissions: [submission()] });
  mocks.orgSwitches.get.mockResolvedValue(orgSwitch(true));
  mocks.companySwitches.get.mockResolvedValue({ practice_copy: false, guam_today: '2026-12-12', modules: [] });
});

afterEach(() => cleanup());

describe('WebsiteAdmin scope and plan', () => {
  it('stays dark for a firm whose plan lacks Website: no request is sent', async () => {
    mocks.auth.organizationModules = ['org.tax_staff_placeholder'];
    renderAt('/settings/website');
    expect(await screen.findByText(/A website isn’t part of your firm’s plan/)).toBeTruthy();
    expect(mocks.website.overview).not.toHaveBeenCalled();
  });

  it('stays dark for a company without company.website, and waits while the plan is still loading', async () => {
    mocks.entitlesCompany.mockReturnValue(undefined);
    const view = renderAt('/companies/7/website');
    expect(screen.getByText('Checking the plan')).toBeTruthy();
    expect(mocks.website.overview).not.toHaveBeenCalled();
    view.unmount();

    mocks.entitlesCompany.mockReturnValue(false);
    renderAt('/companies/7/website');
    expect(await screen.findByText(/isn’t part of this company’s plan/)).toBeTruthy();
    expect(mocks.website.overview).not.toHaveBeenCalled();
    expect(mocks.entitlesCompany).toHaveBeenCalledWith('company.website', 7);
  });

  it('asks only for the company’s own site from a company page, and only for the firm’s from the firm page', async () => {
    mocks.auth.role = 'client';
    mocks.website.overview.mockResolvedValue(overview({ scope: 'company', company_id: 7, site: site({ company_id: 7 }) }));
    renderAt('/companies/7/website?tab=leads');
    await screen.findByText('Sample Visitor');
    for (const call of [...mocks.website.overview.mock.calls, ...mocks.website.submissions.mock.calls]) {
      expect(call[0]).toEqual({ kind: 'company', companyId: 7 });
    }
    // A client login never reads the firm's switches.
    expect(mocks.orgSwitches.get).not.toHaveBeenCalled();
    cleanup();

    mocks.auth.role = 'org_admin';
    renderAt('/settings/website');
    await screen.findByText('Firm website');
    await waitFor(() => expect(mocks.website.overview).toHaveBeenLastCalledWith({ kind: 'organization', organizationId: 1 }, expect.anything()));
  });

  it('refuses roles the server refuses, without asking it', async () => {
    mocks.auth.role = 'manager';
    renderAt('/companies/7/website');
    expect(await screen.findByText('Only company administrators can manage the website.')).toBeTruthy();
    expect(mocks.website.overview).not.toHaveBeenCalled();
  });
});

describe('WebsiteAdmin address and publishing', () => {
  it('previews the address while it’s chosen, then creates the site with the template', async () => {
    mocks.website.overview.mockResolvedValue(overview({ site: null, pages: [], domains: [] }));
    mocks.website.saveSite.mockResolvedValue({ site: site({ site_host_label: 'harbor-tax' , default_host: `harbor-tax.sites.${BASE}` }), pages: pages() });
    const user = userEvent.setup();
    renderAt('/settings/website');
    const input = await screen.findByLabelText('Web address name');
    await user.type(input, 'Harbor-Tax');
    expect(screen.getByTestId('website-address-preview').textContent).toBe(`harbor-tax.sites.${BASE}`);
    await user.clear(input);
    await user.type(input, 'portal');
    fireEvent.blur(input);
    expect(screen.getByText('That name is reserved. Choose another.')).toBeTruthy();
    await user.clear(input);
    await user.type(input, 'harbor-tax');
    await user.click(screen.getByRole('button', { name: 'Create website' }));
    await waitFor(() => expect(mocks.website.saveSite).toHaveBeenCalledWith({ kind: 'organization', organizationId: 1 }, { site_host_label: 'harbor-tax', template_key: 'accounting_tax_firm' }));
    expect(await screen.findByText(/Website created with starter pages/)).toBeTruthy();
  });

  it('shows a published site’s address read-only and locked', async () => {
    mocks.website.overview.mockResolvedValue(overview({ site: site({ site_host_label_locked: true, status: 'published', first_published_at: '2026-12-03T00:00:00Z' }) }));
    renderAt('/settings/website');
    expect((await screen.findByTestId('website-locked-address')).textContent).toBe(`example-firm.sites.${BASE}`);
    expect(screen.getByText(/This address is permanent because the site has been published/)).toBeTruthy();
    expect(screen.queryByLabelText('Web address name')).toBeNull();
    expect(screen.getByRole('link', { name: /Open the live site/ }).getAttribute('href')).toMatch(new RegExp(`^https://example-firm\\.sites\\.${BASE.replace(/\./g, '\\.')}/?$`));
  });

  it('locks the address while a publish is building', async () => {
    mocks.website.publishing.mockResolvedValue(publishingStatus({ building_release: release({ id: 43, status: 'building', version_number: 3 }) }));
    renderAt('/settings/website');
    expect(await screen.findByText(/can’t change while a publish is in progress/)).toBeTruthy();
  });

  it('asks why publishing is turned off and lists the DNS records to delete', async () => {
    mocks.orgSwitches.update.mockResolvedValue(orgSwitch(false));
    const user = userEvent.setup();
    renderAt('/settings/website');
    await user.click(await screen.findByRole('button', { name: 'Turn off' }));
    const teardown = screen.getByTestId('website-teardown-domains');
    expect(within(teardown).getByText('www.example-firm.test')).toBeTruthy();
    expect(within(teardown).getByRole('link', { name: 'See which records to delete' }).getAttribute('href')).toBe('/settings/website?tab=domains');
    await user.click(screen.getByRole('button', { name: 'Turn off publishing' }));
    expect(screen.getByText(/Enter why you’re turning publishing off/)).toBeTruthy();
    expect(mocks.orgSwitches.update).not.toHaveBeenCalled();
    await user.type(screen.getByLabelText('Reason for turning off'), 'Rebuilding the site');
    const submit = screen.getByRole('button', { name: 'Turn off publishing' });
    fireEvent.click(submit);
    fireEvent.click(submit);
    await waitFor(() => expect(mocks.orgSwitches.update).toHaveBeenCalledTimes(1));
    expect(mocks.orgSwitches.update).toHaveBeenCalledWith(1, 'org.website.publishing', { on: false, expected_id: 71, reason: 'Rebuilding the site' });
  });

  it('turns publishing on once its checks pass', async () => {
    mocks.orgSwitches.get.mockResolvedValue(orgSwitch(false));
    mocks.orgSwitches.update.mockResolvedValue(orgSwitch(true));
    const user = userEvent.setup();
    renderAt('/settings/website');
    await user.click(await screen.findByRole('button', { name: 'Turn on' }));
    await waitFor(() => expect(mocks.orgSwitches.update).toHaveBeenCalledWith(1, 'org.website.publishing', { on: true, expected_id: null, checks: {} }));
  });

  it('tells a company login that its payroll firm turns publishing on and off', async () => {
    mocks.auth.role = 'client';
    mocks.website.overview.mockResolvedValue(overview({ scope: 'company', company_id: 7, publishing_on: false }));
    renderAt('/companies/7/website');
    expect(await screen.findByText('Your payroll firm turns website publishing on and off.')).toBeTruthy();
    expect(mocks.companySwitches.get).not.toHaveBeenCalled();
  });
});

describe('WebsiteAdmin pages, brand and preview', () => {
  it('waits for library results and reports a failed fetch without blaming the selected photo', async () => {
    let reject!: (reason: Error) => void;
    mocks.website.media.mockImplementationOnce(() => new Promise((_, fail) => { reject = fail; }));
    mocks.website.overview.mockResolvedValue(overview({ site: site({ branding: { logo_media_asset_id: 4 } }) }));
    renderAt('/settings/website?tab=content');
    // The picker can mount before the provider's effect starts the request.
    await waitFor(() => expect(mocks.website.media).toHaveBeenCalledTimes(1));
    const picker = await screen.findByLabelText('Logo from library');
    expect(picker.getAttribute('aria-invalid')).toBe('false');
    await act(async () => reject(new Error('Unavailable')));
    expect((await screen.findByRole('alert')).textContent).toContain('The library could not be loaded');
    expect(screen.queryByText('Choose an available file.')).toBeNull();
  });

  it('marks a missing selection only after a successful library fetch', async () => {
    mocks.website.overview.mockResolvedValue(overview({ site: site({ branding: { logo_media_asset_id: 4 } }) }));
    renderAt('/settings/website?tab=content');
    expect(await screen.findByText('Choose an available file.')).toBeTruthy();
    expect(screen.getByLabelText('Logo from library').getAttribute('aria-invalid')).toBe('true');
  });

  it('shows photo errors on blur and on clearing an existing description, then confirms deletion', async () => {
    const user = userEvent.setup();
    const photo = { id: 4, kind: 'photo', alt_text: 'Sample bay', original_filename: 'sample.webp', refs: [] };
    mocks.website.media.mockResolvedValueOnce({ media: [photo] });
    mocks.website.content.mockReturnValue(new Promise(() => {}));
    renderAt('/settings/website?tab=media');
    const existing = await screen.findByDisplayValue('Sample bay');
    await user.clear(existing);
    expect(existing.getAttribute('aria-invalid')).toBe('true');
    expect(screen.getByText('Describe this photo.')).toBeTruthy();
    const uploadAlt = screen.getAllByLabelText('Alt text')[0];
    fireEvent.blur(uploadAlt);
    expect(uploadAlt.getAttribute('aria-invalid')).toBe('true');
    await user.click(screen.getByRole('button', { name: 'Delete' }));
    const dialog = await screen.findByRole('dialog', { name: 'Delete this file?' });
    expect(mocks.website.deleteMedia).not.toHaveBeenCalled();
    await user.click(within(dialog).getByRole('button', { name: 'Confirm deletion' }));
    expect(await screen.findByText('File removed.')).toBeTruthy();
    expect(mocks.website.deleteMedia).toHaveBeenCalledWith({ kind: 'organization', organizationId: 1 }, 4);
    expect(screen.queryByText('Details saved.')).toBeNull();
    await waitFor(() => expect(screen.queryByText('sample.webp')).toBeNull());
  });

  it('clears the library error after a successful refresh', async () => {
    mocks.website.media.mockRejectedValueOnce(new Error('Unavailable'));
    renderAt('/settings/website?tab=media');
    expect((await screen.findByRole('alert')).textContent).toContain('The library could not be loaded');
    fireEvent.change(screen.getByLabelText('Alt text'), { target: { value: 'Sample' } });
    fireEvent.submit(screen.getByRole('button', { name: 'Upload file' }).closest('form')!);
    await waitFor(() => expect(screen.queryByRole('alert')).toBeNull());
    expect(screen.getByText('File uploaded.')).toBeTruthy();
  });

  it('requires alt text for a multipart photo and refreshes the library', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=media');
    const upload = await screen.findByRole('button', { name: 'Upload file' });
    expect(upload.hasAttribute('disabled')).toBe(true);
    const file = new File(['sample'], 'sample.png', { type: 'image/png' });
    await user.upload(screen.getByLabelText(/JPEG, PNG or WebP/), file);
    await user.type(screen.getByLabelText('Alt text'), 'Sample shoreline');
    expect(upload.hasAttribute('disabled')).toBe(false);
    fireEvent.submit(upload.closest('form')!);
    expect(await screen.findByText('File uploaded.')).toBeTruthy();
    const [scope, data] = mocks.website.uploadMedia.mock.calls[0];
    expect(scope).toEqual({ kind: 'organization', organizationId: 1 });
    expect(data.get('kind')).toBe('photo');
    expect(data.get('alt_text')).toBe('Sample shoreline');
    expect(mocks.website.media).toHaveBeenCalledTimes(2);
  });

  it('adds, checks, moves and removes custom pages without removing template pages', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    await user.click(await screen.findByRole('button', { name: 'Add page' }));
    const address = screen.getByLabelText(/Page address/);
    await user.clear(address);
    await user.type(address, 'admin');
    expect(screen.getByText('This address is reserved.')).toBeTruthy();
    expect(address.getAttribute('aria-invalid')).toBe('true');
    await user.clear(address);
    await user.type(address, 'courses');
    await user.click(screen.getByLabelText('Show in navigation'));
    await user.click(screen.getByRole('button', { name: 'Move earlier' }));
    expect(screen.getByText('/courses/')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Delete page' }));
    await user.click(screen.getByRole('button', { name: 'Confirm deletion' }));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Delete page' })).toBeNull());
    expect(mocks.website.deletePage).not.toHaveBeenCalled();
  });

  it('pins Home, disables hidden menu controls, and catches swapped addresses before any writes', async () => {
    const user = userEvent.setup();
    const custom = ['courses', 'workshops'].map((slug, index) => ({
      ...pages()[1], id: 30 + index, page_key: `page-${index}`, title: slug, slug, position: 1 + index,
    }));
    mocks.website.overview.mockResolvedValue(overview({ pages: [pages()[0], ...custom] }));
    renderAt('/settings/website?tab=content&page=page-0');
    expect((await screen.findByRole('button', { name: 'Move earlier' })).hasAttribute('disabled')).toBe(true);
    await user.click(screen.getByLabelText('Show this page on the site'));
    expect(screen.getByLabelText('Show in navigation').hasAttribute('disabled')).toBe(true);
    const address = screen.getByLabelText('Page address');
    await user.clear(address);
    await user.type(address, 'workshops');
    await user.selectOptions(screen.getByLabelText('Page to edit'), 'page-1');
    const next = screen.getByLabelText('Page address');
    await user.clear(next);
    await user.type(next, 'courses');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByText(/courses: .*temporary address/)).toBeTruthy();
    expect(mocks.website.savePage).not.toHaveBeenCalled();
  });

  it.each([204, 404])('deletes a page after a lost save response (delete returns %i)', async (status) => {
    const user = userEvent.setup();
    mocks.website.savePage.mockRejectedValueOnce(new Error('Connection lost'));
    if (status === 404) mocks.website.deletePage.mockRejectedValueOnce(new ApiError('Not found', 404));
    else mocks.website.deletePage.mockResolvedValueOnce(undefined);
    renderAt('/settings/website?tab=content');
    await user.click(await screen.findByRole('button', { name: 'Add page' }));
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByText(/Your other changes are still here/)).toBeTruthy();
    const key = mocks.website.savePage.mock.calls[0][1];
    await user.click(screen.getByRole('button', { name: 'Delete page' }));
    await user.click(screen.getByRole('button', { name: 'Confirm deletion' }));
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
    expect(mocks.website.deletePage).toHaveBeenCalledWith(expect.anything(), key);
    expect(screen.queryByText(/Your other changes are still here/)).toBeNull();
  });

  it('keeps equal-position pages in order when an existing page is saved', async () => {
    const user = userEvent.setup();
    const about = pages()[1];
    const custom = { ...about, id: 30, page_key: 'courses', title: 'Courses', slug: 'courses' };
    mocks.website.overview.mockResolvedValue(overview({ pages: [pages()[0], about, custom] }));
    mocks.website.savePage.mockImplementation(async (_scope, _key, input) => ({ page: { ...about, ...input } }));
    renderAt('/settings/website?tab=content&page=about');
    await user.type(await screen.findByLabelText('Page name in the menu'), ' us');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
    expect(mocks.website.savePage.mock.calls[0][1]).toBe('about');
    expect([...((screen.getByLabelText('Page to edit') as HTMLSelectElement).options)].map((option) => option.value))
      .toEqual(['home', 'about', 'courses']);
  });

  it('counts hidden pages at the limit and frees a slot after confirmed deletion', async () => {
    const user = userEvent.setup();
    const custom = Array.from({ length: 7 }, (_, index) => ({
      ...pages()[1], id: 30 + index, page_key: `page-${index}`, title: `Class ${index}`, slug: `class-${index}`, position: 5 + index, visible: false,
    }));
    mocks.website.overview.mockResolvedValue(overview({ pages: [...pages(), ...custom] }));
    renderAt('/settings/website?tab=content&page=page-6');
    expect(await screen.findByText(/12 of 12 pages/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Add page' }).hasAttribute('disabled')).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Delete page' }));
    await user.click(screen.getByRole('button', { name: 'Confirm deletion' }));
    expect(await screen.findByText(/11 of 12 pages/)).toBeTruthy();
    expect(mocks.website.deletePage).toHaveBeenCalledWith(expect.anything(), 'page-6');
    expect(screen.getByRole('button', { name: 'Add page' }).hasAttribute('disabled')).toBe(false);
  });

  it('previews unsaved edits, keeps them across a reload, and saves only what changed', async () => {
    mocks.website.savePage.mockImplementation(async (_scope, pageKey, input) => ({ page: { ...pages().find((item) => item.page_key === pageKey)!, ...input } }));
    const user = userEvent.setup();
    const view = renderAt('/settings/website?tab=content');
    const heading = await screen.findByLabelText('Heading');
    await user.clear(heading);
    await user.type(heading, 'Year-round tax help');
    const preview = screen.getByTestId('website-preview-frame');
    expect(within(preview).getByRole('heading', { name: 'Year-round tax help' })).toBeTruthy();
    expect(screen.getByText('You have unsaved changes.')).toBeTruthy();
    // The preview is the page, not the tab: the app's title is left alone.
    expect(document.title).not.toContain('Year-round tax help');

    view.unmount();
    renderAt('/settings/website?tab=content');
    expect(await screen.findByText(/We kept your unsaved changes from earlier/)).toBeTruthy();
    expect((screen.getByLabelText('Heading') as HTMLInputElement).value).toBe('Year-round tax help');

    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(mocks.website.savePage).toHaveBeenCalledTimes(1));
    expect(mocks.website.savePage.mock.calls[0][1]).toBe('home');
    expect(mocks.website.savePage.mock.calls[0][2].sections[0]).toMatchObject({ type: 'hero', heading: 'Year-round tax help' });
    expect(mocks.website.saveSite).not.toHaveBeenCalled();
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
    expect(window.sessionStorage.getItem('website-draft:org-1')).toBeNull();
  });

  it('blocks saving an empty required field and an unsafe link, with plain reasons', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    const heading = await screen.findByLabelText('Heading');
    await user.clear(heading);
    const link = screen.getByLabelText('Button link (optional)');
    await user.clear(link);
    await user.type(link, 'javascript:alert(1)');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    expect(await screen.findByText('Fix these before saving:')).toBeTruthy();
    expect(screen.getByText(/Home, section 1 \(Large banner\): fill in heading\./)).toBeTruthy();
    expect(screen.getByText(/button link must start with https:\/\/ or \//)).toBeTruthy();
    expect(mocks.website.savePage).not.toHaveBeenCalled();
  });

  it('trims the favicon URL only on save and omits it when cleared with spaces', async () => {
    mocks.website.saveSite.mockImplementation(async (_scope, input) => ({ site: site(input), pages: pages() }));
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    const favicon = await screen.findByLabelText<HTMLInputElement>('Favicon URL (optional)');
    const url = 'https://example.com/icon.png';
    await user.click(favicon);
    await user.paste(' ' + url + ' ');
    expect(favicon.value).toBe(' ' + url + ' ');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(favicon.value).toBe(url));
    expect(mocks.website.saveSite.mock.calls[0][1].seo_metadata).toEqual({ favicon_url: url });

    await user.clear(favicon);
    await user.paste('   ');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(mocks.website.saveSite).toHaveBeenCalledTimes(2));
    expect(mocks.website.saveSite.mock.calls[1][1].seo_metadata).not.toHaveProperty('favicon_url');
    await waitFor(() => expect(favicon.value).toBe(''));
  });

  it('gives brand color contrast feedback and saves brand changes to the site', async () => {
    mocks.website.saveSite.mockImplementation(async (_scope, input) => ({ site: site({ ...input, updated_at: '2026-12-06T00:00:00Z' }), pages: pages() }));
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    const color = await screen.findByLabelText('Brand color (optional)');
    await user.type(color, '#ffff00');
    expect(screen.getByText(/Easy to read with dark text/)).toBeTruthy();
    await user.clear(color);
    await user.type(color, '#777777');
    expect(screen.getByText(/Text can’t be read clearly on this color/)).toBeTruthy();
    await user.clear(color);
    await user.type(color, '#1d3a5f');
    expect(screen.getByText(/Easy to read: white text on this color/)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(mocks.website.saveSite).toHaveBeenCalledWith(
      { kind: 'organization', organizationId: 1 },
      expect.objectContaining({ branding: { display_name: 'Example Firm', primary_color: '#1d3a5f' } }),
    ));
  });

  it('keeps the chosen page and preview width in the address', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    await user.click(await screen.findByRole('radio', { name: 'About' }));
    await user.click(screen.getByRole('radio', { name: 'Phone width' }));
    expect(currentLocation).toBe('/settings/website?tab=content&page=about&view=phone');
    expect(within(screen.getByTestId('website-preview-frame')).getByRole('heading', { name: 'About us' })).toBeTruthy();
  });

  it('moves between preview pages without leaving the editor, and never sends a preview form', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    const preview = await screen.findByTestId('website-preview-frame');
    await user.click(within(preview).getAllByRole('link', { name: 'Contact' })[0]);
    expect(currentLocation).toBe('/settings/website?tab=content');
    const form = preview.querySelector('form');
    expect(form).toBeTruthy();
    fireEvent.submit(form!);
    expect(await screen.findByText('Forms send only from the published site. Nothing was sent.')).toBeTruthy();
  });

  it('lets a company viewer look without changing anything', async () => {
    mocks.auth.role = 'client';
    mocks.auth.clientViewer = true;
    mocks.website.overview.mockResolvedValue(overview({ scope: 'company', company_id: 7 }));
    renderAt('/companies/7/website?tab=content');
    expect(await screen.findByText(/You can look at the website but not change it/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Save changes/ })).toBeNull();
    expect((screen.getByLabelText('Heading') as HTMLInputElement).disabled).toBe(true);
  });
});

describe('WebsiteAdmin publish and rollback', () => {
  it('publishes the saved site and rolls back to an earlier release once, after confirming', async () => {
    mocks.website.publish.mockResolvedValue({ release: release({ id: 43, version_number: 3, status: 'building', current: false, rollback_eligible: false }) });
    let resolveRollback: (value: unknown) => void = () => undefined;
    mocks.website.rollback.mockReturnValue(new Promise((resolve) => { resolveRollback = resolve; }));
    const user = userEvent.setup();
    renderAt('/settings/website?tab=publish');
    expect((await screen.findByTestId('website-live-summary')).textContent).toMatch(/Release 2, published/);
    const live = screen.getByTestId('website-release-2');
    expect(within(live).getByText('Live now')).toBeTruthy();
    const earlier = screen.getByTestId('website-release-1');
    expect(within(earlier).getByText('Replaced')).toBeTruthy();
    expect(within(earlier).getByText(/Content fingerprint abcdef012345/)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: /Publish saved changes/ }));
    await waitFor(() => expect(mocks.website.publish).toHaveBeenCalledWith({ kind: 'organization', organizationId: 1 }));
    expect(await screen.findByText(/Release 3 is being published/)).toBeTruthy();

    await user.click(within(screen.getByTestId('website-release-1')).getByRole('button', { name: /Put release 1 back/ }));
    const dialog = await screen.findByRole('dialog');
    const confirm = within(dialog).getByRole('button', { name: 'Roll back' });
    fireEvent.click(confirm);
    fireEvent.click(confirm);
    expect(mocks.website.rollback).toHaveBeenCalledTimes(1);
    expect(mocks.website.rollback).toHaveBeenCalledWith({ kind: 'organization', organizationId: 1 }, 41);
    await act(async () => { resolveRollback({ site: site(), release: release({ current: true }) }); });
    expect(await screen.findByText('Release 1 is live again.')).toBeTruthy();
  });

  it('warns that unsaved editor changes aren’t published, and explains what blocks publishing', async () => {
    window.sessionStorage.setItem('website-draft:org-1', JSON.stringify({ base_stamp: 'x', state: { template_key: 'accounting_tax_firm', branding: {}, seo_metadata: {}, pages: [] } }));
    mocks.website.publishing.mockResolvedValue(publishingStatus({
      publishing_on: false,
      readiness_checks: [{ key: 'website_publishing_on', label: 'Website publishing is on', status: 'failed' }],
    }));
    renderAt('/settings/website?tab=publish');
    expect(await screen.findByText(/A publish uses the saved website only/)).toBeTruthy();
    expect(screen.getByText('Before you can publish')).toBeTruthy();
    expect((screen.getByRole('button', { name: /Publish saved changes/ }) as HTMLButtonElement).disabled).toBe(true);
  });
});

describe('WebsiteAdmin own domains', () => {
  it('shows usage, DNS records and checks DNS once per tap', async () => {
    let resolveVerify: (value: unknown) => void = () => undefined;
    mocks.website.verifyDomain.mockReturnValue(new Promise((resolve) => { resolveVerify = resolve; }));
    renderAt('/settings/website?tab=domains');
    expect(await screen.findByText('1 of 2 used')).toBeTruthy();
    const card = screen.getByTestId('website-domain-31');
    expect(within(card).getByText('Waiting for DNS')).toBeTruthy();
    expect(within(card).getByText('_site-verify.www.example-firm.test')).toBeTruthy();
    expect(within(card).getByText(`example-firm.sites.${BASE}`)).toBeTruthy();
    expect(within(card).getByText('Use an ALIAS record for a root domain.')).toBeTruthy();
    const check = within(card).getByRole('button', { name: /Check DNS/ });
    fireEvent.click(check);
    fireEvent.click(check);
    expect(mocks.website.verifyDomain).toHaveBeenCalledTimes(1);
    await act(async () => {
      resolveVerify({ domain: domain(), check: { txt_record_found: false, cname_target: null, cname_ok: false, lookup_failed: false, ownership_proven: false }, message: 'We couldn’t find the TXT record yet.' });
    });
    expect(await within(card).findByText('We couldn’t find the TXT record yet.')).toBeTruthy();
  });

  it('stops at the plan’s domain limit', async () => {
    mocks.website.domains.mockResolvedValue({ custom_domain_limit: 1, active_claims_count: 1, domains: [domain()] });
    renderAt('/settings/website?tab=domains');
    expect(await screen.findByText('1 of 1 used')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Add domain' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText(/All of your plan’s domains are in use/)).toBeTruthy();
  });

  it('adds a domain and explains a limit refusal from the server', async () => {
    mocks.website.domains.mockResolvedValue({ custom_domain_limit: 2, active_claims_count: 0, domains: [] });
    mocks.website.addDomain.mockRejectedValueOnce(new ApiError('limit', 422, undefined, { code: 'custom_domain_limit_exceeded' }));
    const user = userEvent.setup();
    renderAt('/settings/website?tab=domains');
    const input = await screen.findByLabelText('Domain');
    await user.type(input, 'https://www.example-firm.test/');
    await user.click(screen.getByRole('button', { name: 'Add domain' }));
    expect(screen.getByText('Enter just the domain, without https:// or a page path.')).toBeTruthy();
    await user.clear(input);
    await user.type(input, 'WWW.Example-Firm.test');
    await user.click(screen.getByRole('button', { name: 'Add domain' }));
    await waitFor(() => expect(mocks.website.addDomain).toHaveBeenCalledWith({ kind: 'organization', organizationId: 1 }, 'www.example-firm.test'));
    expect(await screen.findByText(/Your plan includes 2 of your own domains/)).toBeTruthy();
  });

  it('warns about leftover DNS records before and after removing a domain', async () => {
    mocks.website.removeDomain.mockResolvedValue({
      domain: domain({ dns_status: 'removed' }),
      dangling_dns_warning: 'Delete the DNS records for www.example-firm.test at your DNS provider.',
    });
    const user = userEvent.setup();
    renderAt('/settings/website?tab=domains');
    await user.click(await screen.findByRole('button', { name: /Remove/ }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByTestId('website-remove-domain-warning').textContent).toMatch(/delete this domain’s CNAME \(or ALIAS\) record and its TXT record/);
    const confirm = within(dialog).getByRole('button', { name: 'Remove domain' });
    fireEvent.click(confirm);
    fireEvent.click(confirm);
    await waitFor(() => expect(mocks.website.removeDomain).toHaveBeenCalledTimes(1));
    expect(await screen.findByText('Delete the DNS records for www.example-firm.test at your DNS provider.')).toBeTruthy();
  });
});

describe('WebsiteAdmin leads inbox', () => {
  it('filters by status and form in the address, and shows which fields lost sensitive numbers', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=leads');
    expect(await screen.findByText('Sample Visitor')).toBeTruthy();
    expect(screen.getByText('Sensitive numbers removed: Message, Phone')).toBeTruthy();
    expect(screen.queryByText(/My number is/)).toBeNull();
    await user.click(screen.getByRole('button', { name: 'In progress' }));
    await user.click(screen.getByRole('button', { name: 'Business tax inquiry' }));
    expect(currentLocation).toBe('/settings/website?tab=leads&status=in_progress&kind=business_tax_inquiry');
    await waitFor(() => expect(mocks.website.submissions).toHaveBeenLastCalledWith(
      { kind: 'organization', organizationId: 1 }, { status: 'in_progress', form_kind: 'business_tax_inquiry' }, expect.anything(),
    ));
  });

  it('changes a lead’s status and erases one only after confirming', async () => {
    mocks.website.updateSubmission.mockResolvedValue({ submission: submission({ status: 'resolved' }) });
    mocks.website.purgeSubmission.mockResolvedValue({ submission: submission({ submitter_name: null, submitter_email: null, submitter_phone: null, payload: {}, purged_at: '2026-12-06T00:00:00Z' }) });
    const user = userEvent.setup();
    renderAt('/settings/website?tab=leads');
    await user.selectOptions(await screen.findByLabelText('Status for Sample Visitor'), 'resolved');
    await waitFor(() => expect(mocks.website.updateSubmission).toHaveBeenCalledWith({ kind: 'organization', organizationId: 1 }, 61, 'resolved'));
    await user.click(screen.getByRole('button', { name: 'Erase message from Sample Visitor' }));
    const dialog = await screen.findByRole('dialog');
    const confirm = within(dialog).getByRole('button', { name: 'Erase message' });
    fireEvent.click(confirm);
    fireEvent.click(confirm);
    await waitFor(() => expect(mocks.website.purgeSubmission).toHaveBeenCalledTimes(1));
    expect(await screen.findByText('Erased')).toBeTruthy();
    expect(screen.queryByText('visitor@example.test')).toBeNull();
  });
});

describe('WebsiteAdmin R1 follow-ups', () => {
  it('gives a platform admin no shortcut: it waits for the plan and sends nothing meanwhile', async () => {
    mocks.auth.role = 'super_admin';
    mocks.entitlesOrganization.mockReturnValue(undefined);
    renderAt('/settings/website');
    expect(screen.getByText('Checking the plan')).toBeTruthy();
    expect(mocks.website.overview).not.toHaveBeenCalled();
    cleanup();

    mocks.entitlesOrganization.mockReturnValue(false);
    renderAt('/settings/website');
    expect(await screen.findByText(/A website isn’t part of your firm’s plan/)).toBeTruthy();
    expect(mocks.website.overview).not.toHaveBeenCalled();
  });

  it('stays dark when the server says Website is only permitted by an advisory plan, not entitled', async () => {
    mocks.website.overview.mockResolvedValue(overview({ entitled: false, permitted: true }));
    renderAt('/settings/website');
    expect(await screen.findByText(/A website isn’t part of your firm’s plan/)).toBeTruthy();
    expect(screen.queryByRole('navigation', { name: 'Website settings' })).toBeNull();
    expect(mocks.orgSwitches.get).not.toHaveBeenCalled();
  });

  it('saves the template before the pages when moving to the tax firm template, and pages first when leaving it', async () => {
    const order: string[] = [];
    mocks.website.saveSite.mockImplementation(async (_scope, input) => { order.push('site'); return { site: site({ ...input }), pages: pages() }; });
    mocks.website.savePage.mockImplementation(async (_scope, pageKey, input) => { order.push(`page:${pageKey}`); return { page: { ...pages().find((item) => item.page_key === pageKey)!, ...input } }; });
    mocks.website.overview.mockResolvedValue(overview({ site: site({ template_key: 'employer_business' }) }));
    const user = userEvent.setup();
    const view = renderAt('/settings/website?tab=content&page=contact');
    await user.click(await screen.findByRole('radio', { name: 'Accounting & tax firm' }));
    await user.selectOptions(screen.getByLabelText('Which form'), 'business_tax_inquiry');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(order).toEqual(['site', 'page:contact']));
    view.unmount();
    window.sessionStorage.clear();

    order.length = 0;
    mocks.website.overview.mockResolvedValue(overview());
    renderAt('/settings/website?tab=content&page=about');
    await user.click(await screen.findByRole('radio', { name: 'Small business employer' }));
    await user.clear(screen.getByLabelText('Heading (optional)'));
    await user.type(screen.getByLabelText('Heading (optional)'), 'Who we are');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(order).toEqual(['page:about', 'site']));
  });

  it('marks a restored draft stale when another admin saved only a page since', async () => {
    const draftState = editorStateFrom(site(), pages());
    draftState.pages[1] = { ...draftState.pages[1], title: 'About the firm' };
    window.sessionStorage.setItem('website-draft:org-1', JSON.stringify({ base_stamp: websiteDraftStamp(site(), pages()), state: draftState }));
    const newer = pages().map((item) => (item.page_key === 'services' ? { ...item, updated_at: '2026-12-09T00:00:00Z' } : item));
    mocks.website.overview.mockResolvedValue(overview({ pages: newer }));
    renderAt('/settings/website?tab=content&page=about');
    expect(await screen.findByText(/someone saved the website since you started/)).toBeTruthy();
  });

  it('ignores a draft in the wrong shape and shows the saved site', async () => {
    window.sessionStorage.setItem('website-draft:org-1', JSON.stringify({ base_stamp: 'x', state: { template_key: 'accounting_tax_firm', pages: 'oops' } }));
    renderAt('/settings/website?tab=content');
    expect(((await screen.findByLabelText('Heading')) as HTMLInputElement).value).toBe('Trusted tax help');
    expect(screen.queryByText(/We kept your unsaved changes/)).toBeNull();
  });

  it('uses the template’s own colors as the color examples', async () => {
    mocks.website.overview.mockResolvedValue(overview({ site: site({ template_key: 'employer_business' }) }));
    renderAt('/settings/website?tab=content');
    expect((await screen.findByLabelText('Brand color (optional)')).getAttribute('placeholder')).toBe('#7c2d12');
    expect(screen.getByLabelText('Accent color (optional)').getAttribute('placeholder')).toBe('#0f766e');
  });

  it('refuses a logo address with a user name and password in it', async () => {
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    await user.type(await screen.findByLabelText('Logo web address (optional, https://)'), 'https://user:secret@example.test/logo.png');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    expect(await screen.findByText(/Logo web address: use a full address that starts with https:\/\//)).toBeTruthy();
    expect(mocks.website.saveSite).not.toHaveBeenCalled();
  });

  it('reloads the page’s status once a running publish finishes', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const building = release({ id: 43, version_number: 3, status: 'building', current: false, rollback_eligible: false, published_at: null });
      mocks.website.publishing.mockResolvedValueOnce(publishingStatus({ building_release: building }));
      mocks.website.releases.mockResolvedValueOnce({ releases: [building] });
      renderAt('/settings/website?tab=publish');
      expect(await screen.findByText(/Release 3 is being published/)).toBeTruthy();
      const before = mocks.website.overview.mock.calls.length;
      await act(async () => { await vi.advanceTimersByTimeAsync(4500); });
      await waitFor(() => expect(mocks.website.overview.mock.calls.length).toBe(before + 1));
    } finally {
      vi.useRealTimers();
    }
  });

  it('offers Check DNS only for domains that can still be checked, and never a copy of a missing address', async () => {
    const waiting = domain({ id: 32, hostname: 'shop.example-firm.test', verification: {
      txt_record: { type: 'TXT', name: '_site-verify.shop.example-firm.test', value: 'token-2' },
      routing_record: { type: 'CNAME', name: 'shop.example-firm.test', value: null },
    } });
    mocks.website.domains.mockResolvedValue({ custom_domain_limit: 2, active_claims_count: 2, domains: [domain({ dns_status: 'verified', ssl_status: 'pending' }), waiting] });
    renderAt('/settings/website?tab=domains');
    const verified = await screen.findByTestId('website-domain-31');
    expect(within(verified).queryByRole('button', { name: /Check DNS/ })).toBeNull();
    const pending = screen.getByTestId('website-domain-32');
    expect(within(pending).getByRole('button', { name: /Check DNS/ })).toBeTruthy();
    expect(within(pending).getByText(/Not ready yet: the platform’s website address isn’t set up/)).toBeTruthy();
    expect(within(pending).queryByRole('button', { name: 'Copy CNAME record value' })).toBeNull();
    expect(within(pending).queryByText('null')).toBeNull();
  });

  it('refuses to offer company publishing once company.website leaves the plan', async () => {
    mocks.auth.role = 'admin';
    mocks.website.overview.mockResolvedValue(overview({ scope: 'company', company_id: 7, publishing_on: false }));
    mocks.companySwitches.get.mockResolvedValue({ practice_copy: false, guam_today: '2026-12-12', modules: [{
      key: 'company.website.publishing', label: 'Website publishing', on: false, latest_id: null, parent_label: null, parent_on: true,
      required_checks: {}, activation_blocker: null, combined_status: 'not_in_plan', missed_notifications: 0, history: [],
    }] });
    renderAt('/companies/7/website');
    expect(await screen.findByText('Website isn’t part of this company’s plan.')).toBeTruthy();
    expect((screen.getByRole('button', { name: /Turn on/ }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('shows form choices as words and makes the email and phone links full-size tap targets', async () => {
    mocks.website.submissions.mockResolvedValue({ submissions: [submission({
      form_kind: 'business_tax_inquiry',
      payload: { entity_type: 'sole_proprietor', preferred_contact: 'phone', services: ['business_tax_return', 'bookkeeping'], message: 'Hello' },
      redacted_sensitive_patterns: false,
    })] });
    const user = userEvent.setup();
    renderAt('/settings/website?tab=leads');
    await user.click(await screen.findByRole('button', { name: 'Open message from Sample Visitor' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText('Sole proprietor')).toBeTruthy();
    expect(within(dialog).getByText('Preferred contact').nextElementSibling?.textContent).toBe('Phone');
    expect(within(dialog).getByText('Business tax return, Bookkeeping')).toBeTruthy();
    expect(within(dialog).queryByText(/sole_proprietor|business_tax_return/)).toBeNull();
    expect(within(dialog).getByRole('link', { name: 'visitor@example.test' }).className).toContain('min-h-11');
    expect(within(dialog).getByRole('link', { name: '671-555-0100' }).className).toContain('min-h-11');
  });

  it('locks the editor while a save is pending, so nothing typed meanwhile is overwritten, and unlocks when it settles', async () => {
    let finishSave: (value: unknown) => void = () => undefined;
    mocks.website.savePage.mockReturnValue(new Promise((resolve) => { finishSave = resolve; }));
    const user = userEvent.setup();
    renderAt('/settings/website?tab=content');
    const heading = await screen.findByLabelText('Heading');
    await user.clear(heading);
    await user.type(heading, 'Saved heading');
    await user.click(screen.getByRole('button', { name: /Save changes/ }));
    await waitFor(() => expect(mocks.website.savePage).toHaveBeenCalledTimes(1));
    for (const label of ['Heading', 'Business name on the site', 'Site title (optional)', 'Page name in the menu']) {
      expect((screen.getByLabelText(label) as HTMLInputElement).disabled).toBe(true);
    }
    expect((screen.getByRole('button', { name: 'Add section' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('radio', { name: 'Small business employer' }) as HTMLButtonElement).disabled).toBe(true);

    await act(async () => {
      finishSave({ page: { ...pages()[0], sections: [{ id: 'hero-main', type: 'hero', heading: 'Saved heading', cta_label: 'Contact us', cta_url: '/contact' }] } });
    });
    expect(await screen.findByText('Everything is saved.')).toBeTruthy();
    const unlocked = screen.getByLabelText('Heading') as HTMLInputElement;
    expect(unlocked.disabled).toBe(false);
    expect(unlocked.value).toBe('Saved heading');
  });
});

