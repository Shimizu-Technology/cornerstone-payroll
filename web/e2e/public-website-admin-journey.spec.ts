import { expect, test, type Page, type Route } from '@playwright/test';

// Phase 3 Journey J3 (#992), at 390px and 1280px: a firm admin chooses and
// previews the site's address, creates the Accounting & Tax Firm site, turns
// publishing on, edits a page (the draft survives a reload), publishes,
// publishes again and rolls back in one step, connects its own domain (DNS
// records, check, plan limit), works the leads inbox (redaction flags,
// status, erase), then turns publishing off with the DNS clean-up warning.
// A company admin sees only that company's site and leads, and a firm whose
// plan lacks Website sees nothing and sends nothing.
//
// The API is mocked; every person, firm and domain is fictional (example.test).

type Json = Record<string, unknown>;

const BASE = 'sites-platform.example.test';
const ORG_PATH = '/admin/organizations/1/website';
const COMPANY_PATH = '/admin/companies/7/website';
const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 800 }, mobile: false },
  { name: 'wide', viewport: { width: 1440, height: 900 }, mobile: false },
] as const;

const LONG_LEAD: Json = {
  id: 62, reference_uuid: '1d5c7a8f-2222-4333-8444-a55566667777', form_kind: 'business_tax_inquiry', status: 'in_progress',
  submitter_name: 'Sample Visitor With An Exceptionally Long Registered Business Contact Name',
  submitter_email: 'a.very.long.mailbox.name.for.testing.wrapping@example-very-long-subdomain.example.test', submitter_phone: '671-555-0101',
  payload: { subject: 'Question-about-quarterly-filings-and-payroll-for-a-brand-new-location-opening-next-spring-with-more-staff', message: 'Long message.', redacted_fields: ['message', 'phone', 'source_path'] },
  redacted_sensitive_patterns: true, source_hostname: `sample-firm.sites.${BASE}`, submitted_at: '2026-12-10T22:15:00Z', purged_at: null,
};

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll, `page is ${widths.scroll}px wide in a ${widths.inner}px window`).toBeLessThanOrEqual(widths.inner);
}

async function smallTargets(page: Page, selector: string): Promise<string[]> {
  return page.locator(selector).evaluateAll((elements) => elements
    .filter((element) => (element as HTMLElement).offsetParent !== null && !(element as HTMLButtonElement).disabled)
    .filter((element) => (element as HTMLElement).getBoundingClientRect().height < 44)
    .map((element) => `${element.textContent?.trim() || element.getAttribute('aria-label')} (${Math.round((element as HTMLElement).getBoundingClientRect().height)}px)`));
}

function seedPages(): Json[] {
  const base = { seo_title: null, seo_description: null, visible: true, updated_at: '2026-12-10T00:00:00Z' };
  return [
    { ...base, id: 11, page_key: 'home', title: 'Home', slug: '/', position: 0, sections: [{ id: 'hero-main', type: 'hero', heading: 'Trusted Tax & Accounting Advisory', cta_label: 'Contact Us', cta_url: '/contact' }] },
    { ...base, id: 12, page_key: 'about', title: 'About', slug: 'about', position: 1, sections: [{ id: 'about-body', type: 'rich_text', heading: 'About Us', body: 'Tell visitors about your organization.' }] },
    { ...base, id: 13, page_key: 'services', title: 'Services', slug: 'services', position: 2, sections: [{ id: 'services-list', type: 'service_cards', heading: 'Our Services', items: [{ title: 'Tax Preparation & Advisory' }] }] },
    { ...base, id: 14, page_key: 'resource', title: 'Tax Resources', slug: 'resources', position: 3, sections: [{ id: 'resource-links', type: 'resource_links', heading: 'Helpful Forms & Resources', items: [{ title: 'Form 2848 help', url: '/contact' }] }] },
    { ...base, id: 15, page_key: 'contact', title: 'Contact', slug: 'contact', position: 4, sections: [{ id: 'contact-form', type: 'form_embed', heading: 'Get in Touch', form_kind: 'contact' }] },
  ];
}

interface World {
  role: 'org_admin' | 'client' | 'website_editor';
  organizationModules: string[];
  site: Json | null;
  pages: Json[];
  publishingOn: boolean;
  releases: Json[];
  domains: Json[];
  domainLimit: number;
  submissions: Json[];
  /** Polls of a building release before its mocked job finishes. */
  buildPolls: number;
}

interface Seen {
  paths: string[];
  savedSites: Json[];
  savedPages: Array<{ key: string; body: Json }>;
  switchChanges: Json[];
  publishes: number;
  rollbacks: number[];
  verifies: number[];
  removed: number[];
  statusChanges: Array<{ id: number; status: string }>;
  purged: number[];
}

function newWorld(overrides: Partial<World> = {}): World {
  return {
    role: 'org_admin', organizationModules: ['org.firm_ops', 'org.website'], site: null, pages: [], publishingOn: false, releases: [], domains: [],
    domainLimit: 1, buildPolls: 0,
    submissions: [{
      id: 61, reference_uuid: '0c4b6f7e-1111-4222-8333-944455556666', form_kind: 'contact', status: 'new', submitter_name: 'Sample Visitor',
      submitter_email: 'visitor@example.test', submitter_phone: '671-555-0100',
      payload: { subject: 'Help with my return', message: 'Please call me. My number was [removed].', redacted_fields: ['message'] },
      redacted_sensitive_patterns: true, source_hostname: `sample-firm.sites.${BASE}`, submitted_at: '2026-12-11T00:00:00Z', purged_at: null,
    }],
    ...overrides,
  };
}

function siteRecord(label: string, overrides: Json = {}): Json {
  return {
    id: 5, organization_id: 1, company_id: null, site_host_label: label, site_host_label_locked: false, default_host: `${label}.sites.${BASE}`,
    template_key: 'accounting_tax_firm', status: 'draft', branding: {}, seo_metadata: {}, published_release_id: null, first_published_at: null,
    created_at: '2026-12-10T00:00:00Z', updated_at: '2026-12-10T00:00:00Z', ...overrides,
  };
}

function serializeRelease(world: World, release: Json): Json {
  const current = world.site?.published_release_id === release.id && world.site?.status === 'published';
  return { ...release, current, rollback_eligible: !current && ['live', 'rolled_back', 'unpublished'].includes(String(release.status)) };
}

function domainRecord(world: World, hostname: string): Json {
  const host = String(world.site?.default_host);
  return {
    id: 31, hostname, dns_status: 'pending', ssl_status: 'pending', verification_token: 'site-verify-0123456789', claim_expires_at: '2026-12-19T00:00:00Z',
    verified_at: null, dangling_dns_warning_at: null, is_primary: true, ownership_proven: false, serving: false,
    verification: {
      txt_record: { type: 'TXT', name: `_site-verify.${hostname}`, value: 'site-verify-0123456789' },
      routing_record: { type: 'CNAME', name: hostname, value: host, apex_note: 'If this is a root domain that can’t use a CNAME, use an ALIAS or ANAME record pointing at the same target.' },
    },
    dangling_dns_warning: null, created_at: '2026-12-11T00:00:00Z', updated_at: '2026-12-11T00:00:00Z',
  };
}

function orgSwitchStatus(world: World): Json {
  return {
    organization_id: 1, organization_name: 'Sample Tax Firm', enforcement_mode: 'enforced',
    module_switches: [{
      key: 'org.website.publishing', label: 'Website publishing', on: world.publishingOn, open_switch_id: world.publishingOn ? 71 : null,
      expected_id: world.publishingOn ? 71 : null, latest_id: 71, turned_on_at: world.publishingOn ? '2026-12-11T00:00:00Z' : null, turned_on_by: null,
      owning_module: 'org.website', entitled: true, permitted: true, enforcement_mode: 'enforced', second_factor_required: false, checks: {}, ready: true,
      activation_blocker: null, history: [],
      readiness_checks: [
        { key: 'organization_active', label: 'Organization is active', status: 'passed', detail: 'Organization is active.' },
        { key: 'website_isolation_ready', label: 'Website data isolation is ready', status: 'passed', detail: 'Website data isolation is ready.' },
      ],
    }],
  };
}

async function mockApi(page: Page, world: World): Promise<Seen> {
  const seen: Seen = { paths: [], savedSites: [], savedPages: [], switchChanges: [], publishes: 0, rollbacks: [], verifies: [], removed: [], statusChanges: [], purged: [] };
  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const method = request.method();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    const body = () => (request.postDataJSON() ?? {}) as Json;
    if (path.includes('/website')) seen.paths.push(`${method} ${path}`);

    if (path.endsWith('/website/media')) return json({ media: [] });
    if (path === '/auth/me') {
      if (world.role === 'website_editor') return json({
        user: { id: 71, role: world.role, name: 'Studio Editor', organization_id: 1, website_company_ids: [7, 8],
          website_companies: [{ id: 7, name: 'Seabird Studio' }, { id: 8, name: 'Harbor Print Workshop' }], company_id: null, assigned_company_ids: [], capabilities: [] },
        roles: { staff: false, client: false, website_editor: true }, features: null,
      });
      const client = world.role === 'client';
      return json({
        user: {
          id: client ? 42 : 3, email: client ? 'owner@example.test' : 'admin@example.test', name: client ? 'Sample Owner' : 'Sample Admin', role: world.role,
          client_access_level: client ? 'manager' : null, organization_id: 1, organization_name: 'Sample Tax Firm', company_id: 7, company_name: 'Sample Bakery',
          assigned_company_ids: [7], capabilities: client ? [] : ['payroll_operations', 'manage_organization', 'manage_organization_modules'], company_capabilities: {},
        },
        roles: { staff: !client, client, employee_links_count: 0, tax_staff: false, tax_workspace_active: false },
        entitlements: client
          ? { company_modules: ['core.payroll', 'company.website'], enforcement_mode: 'enforced' }
          : {
            organization_id: 1, organization_modules: world.organizationModules, organization_enforcement_mode: 'enforced', organization_legacy: false,
            company_id: 7, company_plan: 'base', company_addons: [], company_modules: ['core.payroll'], company_legacy: false, payer_type: 'client',
            enforcement_mode: 'enforced',
            limits_summary: {
              live_payroll_clients: { count: 1, limit: null, unlimited: true, over_limit: false },
              staff_seats: { count: 2, regular_limit: null, seasonal_limit: 0, seasonal_seats_active_until: null, seasonal_boost_active: false, capacity: null, unlimited: true, over_limit: false },
              custom_domain_limit: 1,
            },
          },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Sample Bakery', organization_id: 1, organization_name: 'Sample Tax Firm', active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: world.role !== 'client' });
    }

    // ── Organization module switch ───────────────────────────────────────
    if (path === '/admin/organizations/1/module_switches') return json(orgSwitchStatus(world));
    if (path === '/admin/organizations/1/module_switches/org.website.publishing' && method === 'PATCH') {
      const change = body();
      seen.switchChanges.push(change);
      world.publishingOn = change.on === true;
      if (!world.publishingOn && world.site) {
        world.site = { ...world.site, status: 'unpublished' };
        world.domains = world.domains.map((domain) => ({ ...domain, dns_status: 'removed', ssl_status: 'removed', serving: false, verification: null, dangling_dns_warning_at: '2026-12-12T00:00:00Z', dangling_dns_warning: `Delete the DNS records for ${domain.hostname} at your DNS provider.` }));
      }
      return json(orgSwitchStatus(world));
    }

    // ── Website admin (one scope per world) ──────────────────────────────
    const scopePath = world.role !== 'org_admin' ? COMPANY_PATH : ORG_PATH;
    if (!path.startsWith(scopePath)) return json({ data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } });
    const rest = path.slice(scopePath.length);

    if (rest === '' && method === 'GET') {
      return json({
        scope: world.role !== 'org_admin' ? 'company' : 'organization', organization_id: 1, company_id: world.role !== 'org_admin' ? 7 : null, entitled: true, permitted: true,
        publishing_on: world.publishingOn, custom_domain_limit: world.domainLimit, sites_base_domain: BASE, site: world.site, pages: world.pages,
        domains: world.domains, releases_count: world.releases.length,
      });
    }
    if (rest === '' && method === 'PUT') {
      const input = (body().site ?? {}) as Json;
      seen.savedSites.push(input);
      const creating = !world.site;
      world.site = creating ? siteRecord(String(input.site_host_label), { template_key: input.template_key }) : { ...world.site, ...input, updated_at: '2026-12-11T01:00:00Z' };
      if (creating) world.pages = seedPages();
      return json({ site: world.site, pages: world.pages }, creating ? 201 : 200);
    }
    const pageMatch = rest.match(/^\/pages\/([\w-]+)$/);
    if (pageMatch && method === 'PUT') {
      const input = (body().page ?? {}) as Json;
      seen.savedPages.push({ key: pageMatch[1], body: input });
      if (!world.pages.some((item) => item.page_key === pageMatch[1])) world.pages.push({ id: 20, page_key: pageMatch[1] });
      world.pages = world.pages.map((item) => (item.page_key === pageMatch[1] ? { ...item, ...input, updated_at: '2026-12-11T01:00:00Z' } : item));
      return json({ page: world.pages.find((item) => item.page_key === pageMatch[1]) });
    }
    if (rest === '/publishing') {
      const building = world.releases.find((release) => release.status === 'building');
      if (building) {
        world.buildPolls += 1;
        // The mocked publish job finishes after the screen has seen it building once.
        if (world.buildPolls >= 2) {
          world.releases = world.releases.map((release) => (release.status === 'building' ? { ...release, status: 'live', published_at: '2026-12-11T02:00:00Z', deploy_id: `deploy-${release.id}` } : release));
          world.site = { ...world.site, status: 'published', published_release_id: building.id, site_host_label_locked: true, first_published_at: '2026-12-11T02:00:00Z' };
          world.buildPolls = 0;
        }
      }
      const live = world.releases.find((release) => release.id === world.site?.published_release_id);
      const stillBuilding = world.releases.find((release) => release.status === 'building');
      return json({
        publishing_on: world.publishingOn, publisher_configured: true, publisher_unavailable_reason: null, site_status: world.site?.status ?? null,
        default_host: world.site?.default_host ?? null, portal_redirect_url: null,
        live_release: live && world.site?.status === 'published' ? serializeRelease(world, live) : null,
        building_release: stillBuilding ? serializeRelease(world, stillBuilding) : null,
        readiness_checks: [
          { key: 'website_publishing_on', label: 'Website publishing is on', status: world.publishingOn ? 'passed' : 'failed' },
          { key: 'website_publisher_configured', label: 'Static hosting is configured', status: 'passed' },
          { key: 'website_site_created', label: 'The site is set up', status: world.site ? 'passed' : 'failed' },
          { key: 'website_has_visible_page', label: 'At least one page is visible', status: 'passed' },
        ],
        dangling_dns_warnings: [],
      });
    }
    if (rest === '/releases') return json({ releases: [...world.releases].reverse().map((release) => serializeRelease(world, release)) });
    if (rest === '/publish' && method === 'POST') {
      seen.publishes += 1;
      const id = 40 + world.releases.length + 1;
      const release = { id, version_number: world.releases.length + 1, status: 'building', content_sha256: `${id}abcdef0123456789`, file_count: 9, published_by_id: 3, published_at: null, deploy_id: null, deploy_url: null, notes: null, created_at: '2026-12-11T02:00:00Z' };
      world.releases.push(release);
      world.buildPolls = 0;
      return json({ release: serializeRelease(world, release) }, 202);
    }
    const rollbackMatch = rest.match(/^\/releases\/(\d+)\/rollback$/);
    if (rollbackMatch && method === 'POST') {
      const id = Number(rollbackMatch[1]);
      seen.rollbacks.push(id);
      world.releases = world.releases.map((release) => (release.id === world.site?.published_release_id ? { ...release, status: 'rolled_back' } : release.id === id ? { ...release, status: 'live' } : release));
      world.site = { ...world.site, published_release_id: id };
      return json({ site: world.site, release: serializeRelease(world, world.releases.find((release) => release.id === id)!) });
    }
    if (rest === '/domains' && method === 'GET') {
      const active = world.domains.filter((domain) => !['removed', 'expired'].includes(String(domain.dns_status)));
      return json({ custom_domain_limit: world.domainLimit, active_claims_count: active.length, domains: world.domains });
    }
    if (rest === '/domains' && method === 'POST') {
      const domain = domainRecord(world, String(body().hostname));
      world.domains.push(domain);
      return json({ domain }, 201);
    }
    const verifyMatch = rest.match(/^\/domains\/(\d+)\/verify$/);
    if (verifyMatch && method === 'POST') {
      const id = Number(verifyMatch[1]);
      seen.verifies.push(id);
      world.domains = world.domains.map((domain) => (domain.id === id ? { ...domain, dns_status: 'verified', verified_at: '2026-12-11T03:00:00Z', ownership_proven: true } : domain));
      return json({
        domain: world.domains.find((domain) => domain.id === id), message: 'We found your DNS records. HTTPS is being set up, which can take up to an hour.',
        check: { txt_record_found: true, cname_target: world.site?.default_host, cname_ok: true, lookup_failed: false, ownership_proven: true },
      });
    }
    if (rest === '/submissions' && method === 'GET') {
      const status = url.searchParams.get('status');
      const kind = url.searchParams.get('form_kind');
      return json({ submissions: world.submissions.filter((item) => (!status || item.status === status) && (!kind || item.form_kind === kind)) });
    }
    const submissionMatch = rest.match(/^\/submissions\/(\d+)$/);
    if (submissionMatch && method === 'PATCH') {
      const id = Number(submissionMatch[1]);
      const status = String(body().status);
      seen.statusChanges.push({ id, status });
      world.submissions = world.submissions.map((item) => (item.id === id ? { ...item, status } : item));
      return json({ submission: world.submissions.find((item) => item.id === id) });
    }
    const purgeMatch = rest.match(/^\/submissions\/(\d+)\/purge$/);
    if (purgeMatch && method === 'POST') {
      const id = Number(purgeMatch[1]);
      seen.purged.push(id);
      world.submissions = world.submissions.map((item) => (item.id === id ? { ...item, submitter_name: null, submitter_email: null, submitter_phone: null, payload: {}, purged_at: '2026-12-12T00:00:00Z' } : item));
      return json({ submission: world.submissions.find((item) => item.id === id) });
    }
    return json({ error: 'Not found' }, 404);
  });
  return seen;
}

async function openTab(page: Page, name: string): Promise<void> {
  await page.getByRole('navigation', { name: 'Website settings' }).getByRole('link', { name }).click();
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Phase 3 J3 at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    test('training preset creates an employer site', async ({ page }) => {
      const seen = await mockApi(page, newWorld());
      await page.goto('/settings/website');
      const presets = page.getByRole('radiogroup', { name: 'Template' });
      await expect(presets).toHaveAttribute('data-scroll-row');
      await expect(presets).toHaveCSS('flex-wrap', 'nowrap');
      await presets.getByRole('radio', { name: 'Training & tours (image-led)' }).click();
      await page.getByLabel('Web address name').fill('seabird');
      await expectNoSidewaysScroll(page);
      await page.getByRole('button', { name: 'Create website' }).click();
      await expect.poll(() => seen.savedSites).toEqual([{ site_host_label: 'seabird', template_key: 'employer_business', branding: { layout_style: 'training_and_tours' } }]);
    });

    test('training settings validate and save together', async ({ page }) => {
      await page.emulateMedia({ colorScheme: 'light' });
      const site = siteRecord('seabird', { template_key: 'employer_business', branding: { display_name: 'Seabird Training' } });
      const seen = await mockApi(page, newWorld({ site, pages: [seedPages()[0]] }));
      await page.goto('/settings/website?tab=content');
      await page.getByLabel('Layout', { exact: true }).selectOption('training_and_tours');
      await expect(page.getByLabel('Favicon URL (optional)')).toHaveAttribute('maxlength', '500');
      await page.getByLabel('Favicon URL (optional)').fill('https://example.com/icon.png');
      await page.getByLabel('Schema type').selectOption('EducationalOrganization');
      await page.getByLabel('Analytics provider').selectOption('plausible');
      const id = page.getByLabel('Analytics ID', { exact: true });
      await expect(id).toHaveAttribute('maxlength', '253');
      await id.fill('https://example.com');
      await expect(id).toHaveAttribute('aria-invalid', 'true');
      await id.fill('example.com');
      await page.getByRole('button', { name: 'Save changes' }).click();
      await expect.poll(() => seen.savedSites.length).toBe(1);
      expect(seen.savedSites[0]).toMatchObject({ branding: { layout_style: 'training_and_tours' },
        seo_metadata: { favicon_url: 'https://example.com/icon.png', schema_type: 'EducationalOrganization', analytics_provider: 'plausible', analytics_id: 'example.com' } });
      await page.reload();
      await expect(id).toHaveValue('example.com');
      await expectNoSidewaysScroll(page);
      if (process.env.TOUR_EVIDENCE && viewport.width <= 1280) {
        await page.setViewportSize({ width: viewport.width, height: 1700 });
        await page.getByRole('region', { name: 'Search and sharing' }).screenshot({ path: process.env.TOUR_EVIDENCE + '/settings-' + viewport.width + '.png' });
      }
    });

    test('website editor manages team, contacts and alerts without payroll navigation', async ({ page }) => {
      await page.emulateMedia({ colorScheme: 'light' });
      const site = siteRecord('sample-studio', { template_key: 'employer_business',
        branding: { display_name: 'Seabird Studio', primary_color: '#164c51', social_links: [
          { platform: 'instagram', url: 'https://instagram.com/sample', label: 'Instagram' },
          { platform: 'google_maps', url: 'https://www.google.com/maps', label: 'Directions' },
        ] }, notification_settings: { alert_emails: ['studio@example.test', 'events@example.test'] } });
      const members = ['Ari Reed', 'Kai Lane', 'Sam Hart'].map((name, i) => ({
        name, role: ['Creative director', 'Print instructor', 'Studio coordinator'][i], group: i < 2 ? 'Design' : 'Operations',
        image_url: 'https://images.example.test/' + i, image_alt: name, featured: i === 0,
      }));
      const pages = [{ ...seedPages()[0], sections: [
        { type: 'team_roster', heading: 'Meet the team', intro: 'The people behind our print workshops.', items: members },
        { type: 'contact_details', heading: 'Contact the studio', phones: [{ label: 'Bookings', number: '+1 671 555 0101', whatsapp: true }] },
        { type: 'form_embed', heading: 'Plan a visit', form_kind: 'contact', topics: ['Workshops', 'Private events'] },
      ] }];
      const seen = await mockApi(page, newWorld({ role: 'website_editor', site, pages }));
      await page.route('https://images.example.test/**', route => {
        const i = Number(route.request().url().slice(-1));
        const color = ['#225a64', '#a45432', '#373657'][i];
        const skin = ['#c78159', '#f1b080', '#975536'][i];
        return route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 300"><rect width="400" height="300" fill="' + ['#cee6dc', '#f6e3c6', '#dfdcf5'][i] + '"/><circle cx="200" cy="126" r="85" fill="#292430"/><circle cx="200" cy="337" r="130" fill="' + color + '"/><rect x="174" y="165" width="52" height="70" rx="25" fill="' + skin + '"/><ellipse cx="200" cy="139" rx="65" ry="78" fill="' + skin + '"/><path d="M132 126Q129 42 208 48Q275 52 270 120L' + (160 + 35*i) + ' 86Z" fill="#292430"/><circle cx="175" cy="142" r="5"/><circle cx="225" cy="142" r="5"/><path d="M182 175q18 15 36 0" stroke="#502c29" stroke-width="4" fill="none"/></svg>' });
      });
      const capture = async (name: string, fullPage = false) => {
        await expectNoSidewaysScroll(page);
        const dir = process.env.TEAM_EVIDENCE;
        if (dir && viewport.width <= 1280) await page.screenshot({ path: dir + '/' + name + '-' + viewport.width + '.png', fullPage });
      };
      await page.goto('/privacy');
      await expect(page.getByRole('heading', { name: 'Privacy Policy', exact: true })).toBeVisible();
      await page.goto('/terms');
      await expect(page.getByRole('heading', { name: 'Terms of Service', exact: true })).toBeVisible();
      await page.goto('/companies/7/employees');
      await expect(page).toHaveURL(/companies\/7\/website/);
      await expect(page.getByRole('navigation', { name: 'Main' }).getByRole('link')).toHaveText(['Seabird Studio', 'Harbor Print Workshop']);
      await openTab(page, 'Pages & look');
      await expect(page.getByText('Member 1', { exact: true })).toBeVisible();
      await expect(page.getByRole('main')).toHaveCount(1);
      await capture('workspace');
      const focus = async (label: string) => page.getByText(label, { exact: true }).first().evaluate(el => {
        el.scrollIntoView({ block: 'start', behavior: 'instant' });
        window.scrollBy({ top: -48, behavior: 'instant' });
      });
      await focus('Member 1');
      await capture('roster');
      await focus('Social links');
      await capture('settings');
      await expect(page.getByRole('navigation', { name: 'Main' })).toHaveAttribute('data-scroll-row');
      await focus('Inquiry alerts');
      await page.getByLabel(/Include message details/).check();
      await capture('alerts');
      await page.getByRole('button', { name: 'Move down', exact: true }).first().click();
      await page.getByRole('button', { name: 'Save changes', exact: true }).click();
      await expect.poll(() => seen.savedSites.length).toBe(1);
      expect(seen.savedSites[0].notification_settings).toMatchObject({ include_details_in_email: true });
      expect(seen.savedPages[0].body.sections).toMatchObject([{ items: [members[1], members[0], members[2]] }, {}, {}]);
      await page.addInitScript(data => {
        document.addEventListener('DOMContentLoaded', () => {
          const script = document.createElement('script');
          script.id = 'tenant-site-data';
          script.type = 'application/json';
          script.textContent = JSON.stringify(data);
          document.head.appendChild(script);
        });
      }, { site, pages });
      await page.goto('/website-preview/employer_business');
      await expect(page.getByRole('link', { name: 'WhatsApp' })).toHaveAttribute('href', 'https://wa.me/16715550101');
      await page.getByRole('combobox', { name: 'Topic (optional)' }).selectOption('Workshops');
      await page.evaluate(() => window.scrollTo({ top: 0, behavior: 'instant' }));
      await capture('public', true);
    });

    test('library photos, gallery and video links work on a sample site', async ({ page }) => {
      test.setTimeout(120_000);
      await page.emulateMedia({ colorScheme: 'light' });
      const evidence = process.env.MEDIA_EVIDENCE;
      const capture = async (view: string) => {
        await expectNoSidewaysScroll(page);
        if (evidence && viewport.width <= 1280) await page.screenshot({ path: `${evidence}/${view}-${viewport.width}.png`, fullPage: view === 'public' || view === 'office' });
      };
      const site = siteRecord('harbor-finch', { template_key: 'employer_business', branding: { display_name: 'Harbor Finch Studio', primary_color: '#133c42' } });
      const names = ['Sunrise over the bay', 'Island ridges', 'Sunset at the point'];
      const media = names.map((alt_text, index) => ({ id: index + 1, kind: 'photo', alt_text, original_filename: `harbor-${index + 1}.webp`, refs: ['Page /'] }));
      const sections = [
        { type: 'hero', heading: 'Coastal print workshops', subheading: 'Explore color and shape in a hands-on studio session.', media_asset_id: 1 },
        { type: 'photo_gallery', heading: 'From the studio', items: names.map((alt, index) => ({ media_asset_id: index + 1, alt, caption: alt })) },
        { type: 'video_embed', heading: 'Inside a workshop', title: 'Sample studio tour', video_url: 'https://vimeo.com/123456789' },
      ];
      const pages = [{ ...seedPages()[0], sections }];
      await mockApi(page, newWorld({ site, pages }));
      let uploaded = false;
      await page.route('**/website/media', (route) => {
        if (route.request().method() === 'POST') {
          const body = route.request().postDataBuffer()?.toString('latin1') ?? '';
          uploaded = body.includes('filename="sample.webp"') && body.includes('Sample shoreline');
          return route.fulfill({ status: 201, json: { media: media[0] } });
        }
        return route.fulfill({ json: { media } });
      });
      const art = (id: number) => {
        const [sky, sea, hill] = [['#f6c686', '#398b8b', '#174553'], ['#badbd3', '#509cac', '#235255'], ['#ee9769', '#bd6553', '#553655']][id - 1];
        return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 500" width="800" height="500">
          <rect width="800" height="500" fill="${sky}"/><circle cx="${150 * id}" cy="180" r="95" fill="#fff3cd"/>
          <path d="M0 255Q200 170 370 260T800 160V500H0" fill="${sea}"/>
          <path d="M0 330Q150 300 390 330T800 300M100 400H460M325 365H600" fill="none" stroke="#fff3cd" stroke-width="4"/>
          <path d="M0 500V${140 + id * 65}Q150 250 330 480Q590 450 800 ${110 * id}V500" fill="${hill}"/></svg>`;
      };
      // Generate synthetic raster fixtures without loading any external images.
      const photos = await page.evaluate(async (drawings) => Promise.all(drawings.map(async (svg) => {
        const image = new Image();
        image.src = 'data:image/svg+xml,' + encodeURIComponent(svg);
        await image.decode();
        const canvas = document.createElement('canvas');
        canvas.width = 800;
        canvas.height = 500;
        canvas.getContext('2d')!.drawImage(image, 0, 0);
        return canvas.toDataURL('image/webp').split(',')[1];
      })), [1, 2, 3].map(art));
      await page.route(/\/(?:media\/\d+\/content|assets\/media\/\d+.webp)$/, (route) => {
        const id = Number(route.request().url().match(/media\/(\d+)/)?.[1]);
        return route.fulfill({ contentType: 'image/webp', body: Buffer.from(photos[id - 1], 'base64') });
      });
      await page.route('https://player.vimeo.com/**', (route) => route.fulfill({ contentType: 'text/html',
        body: `<body style="display:grid;place-items:center;margin:0;color:white;background:#163941 url(data:image/webp;base64,${photos[1]}) center/cover"><div style="font:24px system-ui;background:#122c3aea;padding:16px 24px;border-radius:10px">Play sample studio tour</div></body>` }));
      await page.goto('/settings/website?tab=media');
      await expect(page.getByText('harbor-1.webp')).toBeVisible();
      await expect.poll(() => page.locator('img[alt="Sunrise over the bay"]').evaluate((img: HTMLImageElement) => img.naturalWidth)).toBe(800);
      await page.getByRole('heading', { name: 'Media library' }).evaluate((el) => {
        el.style.scrollMarginTop = window.innerWidth < 600 ? '90px' : '140px';
        el.scrollIntoView({ block: 'start', behavior: 'instant' });
      });
      await capture('library');
      await page.getByLabel(/JPEG, PNG or WebP/).setInputFiles({ name: 'sample.webp', mimeType: 'image/webp', buffer: Buffer.from(photos[0], 'base64') });
      const upload = page.getByRole('button', { name: 'Upload file' });
      await expect(upload).toBeDisabled();
      await page.getByLabel('Alt text').first().fill('Sample shoreline');
      await upload.click();
      await expect(page.getByText('File uploaded.')).toBeVisible();
      expect(uploaded).toBe(true);
      await openTab(page, 'Pages & look');
      const input = page.getByLabel('YouTube or Vimeo link');
      await input.fill('https://vimeo.com/123?extra=true');
      await expect(input).toHaveAttribute('aria-invalid', 'true');
      await input.fill('https://vimeo.com/123456789');
      await expect(page.locator('iframe[title="Sample studio tour"]')).toHaveAttribute('src', 'https://player.vimeo.com/video/123456789?dnt=1');
      for (const [index, label] of ['Large banner', 'Photo gallery', 'Video embed'].entries()) {
        const heading = page.getByRole('heading', { name: `${index + 1}. ${label}` });
        const target = index === 0 && mobile ? page.getByLabel('Banner photo (optional)') : heading;
        await target.evaluate((el) => {
          el.style.scrollMarginTop = window.innerWidth < 600 ? '120px' : '156px';
          el.scrollIntoView({ block: 'start', behavior: 'instant' });
        });
        if (!mobile) await page.getByTestId('website-preview-frame').evaluate((frame, i) => {
          const content = frame.querySelectorAll('section')[i];
          if (content) frame.scrollTo({ top: frame.scrollTop + content.getBoundingClientRect().top - frame.getBoundingClientRect().top - (i === 0 ? -48 : 50), behavior: 'instant' });
        }, index);
        if (evidence && !mobile && index === 2) {
          await expect(page.frameLocator('iframe').getByText('Play sample studio tour')).toBeVisible();
          await page.frameLocator('iframe').locator('body').evaluate(() => new Promise<void>((done) => requestAnimationFrame(() => done())));
        }
        await capture(['editor', 'gallery', 'embed'][index]);
      }
      await page.addInitScript((data) => {
        document.addEventListener('DOMContentLoaded', () => {
          const script = document.createElement('script');
          script.id = 'tenant-site-data';
          script.type = 'application/json';
          if (location.pathname.endsWith('/accounting_tax_firm')) {
            data.site = { ...data.site, template_key: 'accounting_tax_firm', branding: {
              display_name: 'Harbor Finch Advisory', business_hours: 'Monday to Friday, 9 am to 5 pm',
              address: '8 Sample Avenue', contact_phone: '671-555-0101',
            } };
            data.pages[0].sections = [{ type: 'hero', heading: 'Meet our team', subheading: 'Visit the office or call to arrange a meeting.', media_asset_id: 1 }];
          }
          script.textContent = JSON.stringify(data);
          document.head.appendChild(script);
        });
      }, { site, pages, media: media.map((item) => ({ ...item, src: `/assets/media/${item.id}.webp` })) });
      await page.goto('/website-preview/employer_business');
      await expect(page.getByRole('heading', { name: 'Coastal print workshops' })).toBeVisible();
      await page.locator('iframe').scrollIntoViewIfNeeded();
      await expect(page.frameLocator('iframe').getByText('Play sample studio tour')).toBeVisible();
      await expect.poll(() => page.locator('img').evaluateAll((imgs) => imgs.filter((img) => img.naturalWidth === 800).length)).toBe(4);
      await page.evaluate(() => window.scrollTo({ top: 0, behavior: 'instant' }));
      await expect.poll(() => page.evaluate(() => scrollY)).toBe(0);
      if (evidence) await page.setViewportSize({ width: viewport.width, height: await page.evaluate(() => document.documentElement.scrollHeight) });
      if (evidence) await page.frameLocator('iframe').locator('body').evaluate(() => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))));
      await capture('public');
      await page.setViewportSize(viewport);
      await page.goto('/website-preview/accounting_tax_firm');
      const hero = page.locator('section').filter({ has: page.getByRole('heading', { name: 'Meet our team' }) });
      await expect(hero.getByText('8 Sample Avenue')).toBeVisible();
      await expect.poll(() => hero.locator('img').evaluate((img: HTMLImageElement) => img.naturalWidth)).toBe(800);
      const geometry = await hero.evaluate((section) => {
        const photo = section.querySelector('img')!.getBoundingClientRect();
        const facts = section.querySelector('ul')!.getBoundingClientRect();
        return { below: photo.top >= facts.bottom, beside: photo.left >= facts.right };
      });
      expect(mobile ? geometry.below : geometry.beside).toBe(true);
      await capture('office');
    });

    test('custom pages save, preview and render on the public route', async ({ page }) => {
      const site = siteRecord('harbor-finch', { template_key: 'employer_business', branding: { display_name: 'Harbor Finch Training' } });
      test.setTimeout(90_000);
      const world = newWorld({ site, pages: seedPages().map((item) => item.page_key === 'resource' ? { ...item, title: 'Resources' } : item) });
      const seen = await mockApi(page, world);
      await page.goto('/settings/website?tab=content');
      await page.getByRole('button', { name: 'Add page' }).click();
      await expect(page.getByLabel('Show in navigation')).toBeChecked();
      await page.getByLabel('Page name in the menu').fill('Workshops');
      await page.getByLabel('Page address').fill('workshops');
      const addSection = async (type: string, heading: string) => {
        await page.getByLabel('Add a section').selectOption(type);
        await page.getByRole('button', { name: 'Add section' }).click();
        await page.getByLabel('Heading (optional)', { exact: true }).last().fill(heading);
      };
      await addSection('service_cards', 'Upcoming classes');
      await page.getByLabel('Title', { exact: true }).fill('First aid workshop');
      await page.getByLabel('Price (optional)').fill('$195');
      await page.getByLabel('Duration (optional)').fill('90 minutes');
      await page.getByLabel('Description (optional)', { exact: true }).fill('Practice hands-on skills in a small group.');
      await addSection('jobs_list', 'Join our team');
      await page.getByLabel('Job title').fill('Workshop instructor');
      await page.getByLabel('Department (optional)').fill('Training');
      await page.getByLabel('Location (optional)').fill('Main campus');
      await page.getByLabel('Employment type (optional)').fill('Part time');
      await page.getByLabel('Summary', { exact: true }).fill('Lead weekend workshops for new students.');
      await page.getByLabel('Application link (optional)').fill('/contact');
      await page.getByLabel('Apply button text (optional)').fill('Apply now');
      await addSection('form_embed', 'Ask a question');
      await page.getByRole('button', { name: 'Save changes' }).click();
      await expect(page.getByText('Everything is saved.')).toBeVisible();
      expect(seen.savedPages[0].body).toMatchObject({ title: 'Workshops', slug: 'workshops' });
      await page.reload();
      const preview = page.getByTestId('website-preview-frame');
      await expect(preview.getByText('Workshop instructor')).toBeVisible();
      await expect(preview.getByRole('button', { name: 'Open menu' })).toBeVisible();
      await expect(preview.getByText(/Social Security/)).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      const evidence = process.env.WEBSITE_EVIDENCE;
      const capture = async (view: string, action: string) => {
        if (!evidence || viewport.width > 1280) return;
        console.log(view, viewport.width, await page.evaluate((label) => ({
          overflow: document.documentElement.scrollWidth - innerWidth,
          toggles: [...document.querySelectorAll('button')].filter((el) => el.offsetHeight && /Open menu/.test(el.textContent ?? '')).length,
          top: [...document.querySelectorAll('button')].find((el) => el.textContent?.trim() === label)?.getBoundingClientRect().top,
          height: innerHeight,
        }), action));
        await page.screenshot({ path: `${evidence}/${view}-${viewport.width}.png` });
      };
      await page.getByRole('heading', { name: 'Pages', exact: true }).evaluate((el) => {
        el.style.scrollMarginTop = window.innerWidth < 600 ? '104px' : '150px';
        el.scrollIntoView({ block: 'start', behavior: 'instant' });
      });
      await capture('editor', 'Save changes');
      await page.addInitScript((data) => {
        document.addEventListener('DOMContentLoaded', () => {
          const script = document.createElement('script');
          script.id = 'tenant-site-data';
          script.type = 'application/json';
          if (location.search === '?limit=12') {
            for (let i = 6; i < 12; i++) {
              data.pages.push({ page_key: `class-${i}`, slug: `class-${i}`, title: `Workshop series ${i}`, visible: true, position: i, sections: [] });
            }
          }
          script.textContent = JSON.stringify(data);
          document.head.appendChild(script);
        });
      }, { site, pages: world.pages });
      await page.goto('/website-preview/employer_business/workshops');
      await expect(page.getByRole('heading', { name: 'Workshops' })).toBeVisible();
      await expect(page.getByText('$195 · 90 minutes')).toBeVisible();
      await expect(page.getByRole('link', { name: 'Apply now' })).toHaveAttribute('href', '/website-preview/employer_business/contact');
      await expect(page.getByText(/Social Security/)).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      if (evidence && viewport.width <= 1280) await page.screenshot({ path: `${evidence}/public-${viewport.width}.png`, fullPage: true });
      await page.getByRole('button', { name: 'Send message' }).scrollIntoViewIfNeeded();
      await capture('contact', 'Send message');

      for (const count of [6, 12]) {
        if (count === 12) await page.goto('/website-preview/employer_business/workshops?limit=12');
        const links = mobile
          ? page.getByRole('navigation', { name: 'Footer' }).getByRole('link')
          : page.getByRole('navigation', { name: 'Main' }).getByRole('link');
        await expect(links).toHaveCount(count);
        const rows = await links.evaluateAll((items) => new Set(items.map((item) => item.getBoundingClientRect().top)).size);
        expect(rows).toBe(mobile ? count / 2 : 1);
        await expectNoSidewaysScroll(page);
      }
    });

    test('a firm admin sets up, publishes, rolls back, connects a domain, works leads and turns publishing off', async ({ page }) => {
      test.setTimeout(90_000);
      const world = newWorld();
      const seen = await mockApi(page, world);
      await page.goto('/settings/website');
      await expect(page.getByRole('heading', { name: 'Firm website', level: 1 })).toBeVisible();

      // Choose and preview the address, then create the site.
      const label = page.getByLabel('Web address name');
      await label.fill('sample-firm');
      await expect(page.getByTestId('website-address-preview')).toHaveText(`sample-firm.sites.${BASE}`);
      await expectNoSidewaysScroll(page);
      await page.getByRole('button', { name: 'Create website' }).click();
      await expect.poll(() => seen.savedSites).toEqual([{ site_host_label: 'sample-firm', template_key: 'accounting_tax_firm' }]);
      await expect(page.getByText(/Website created with starter pages/)).toBeVisible();

      // Publishing on: its checks pass.
      await page.getByRole('button', { name: 'Turn on' }).click();
      await expect.poll(() => seen.switchChanges).toEqual([{ on: true, expected_id: null, checks: {} }]);
      await expect(page.getByTestId('website-status-line').getByText('Publishing on')).toBeVisible();

      // Edit the home page; the preview follows and the draft survives a reload.
      await openTab(page, 'Pages & look');
      const heading = page.getByLabel('Heading', { exact: true });
      await heading.fill('Year-round tax help for families and businesses');
      await expect(page.getByTestId('website-preview-frame').getByRole('heading', { name: 'Year-round tax help for families and businesses' })).toBeVisible();
      await page.reload();
      await expect(page.getByText(/We kept your unsaved changes from earlier/)).toBeVisible();
      await expect(page.getByLabel('Heading', { exact: true })).toHaveValue('Year-round tax help for families and businesses');
      await page.getByRole('radio', { name: 'Resources & forms' }).click();
      await expect(page).toHaveURL(/tab=content&page=resource/);
      await expect(page.getByTestId('website-preview-frame').getByRole('heading', { name: 'Helpful Forms & Resources' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      if (mobile) expect(await smallTargets(page, 'main button:not([data-testid="website-preview-frame"] *), main input:not([type="checkbox"]), main label:has(input[type="checkbox"]), main select')).toEqual([]);
      await page.getByRole('button', { name: 'Save changes' }).click();
      await expect.poll(() => seen.savedPages.map((item) => item.key)).toEqual(['home']);
      await expect(page.getByText('Everything is saved.')).toBeVisible();

      // Publish, publish again, then roll back in one step.
      await openTab(page, 'Publish & history');
      await page.getByRole('button', { name: 'Publish saved changes' }).click();
      await expect.poll(() => seen.publishes).toBe(1);
      await expect(page.getByTestId('website-live-summary')).toHaveText(/Release 1, published/, { timeout: 20_000 });
      await page.getByRole('button', { name: 'Publish saved changes' }).click();
      await expect.poll(() => seen.publishes).toBe(2);
      await expect(page.getByTestId('website-live-summary')).toHaveText(/Release 2, published/, { timeout: 20_000 });
      await expect(page.getByTestId('website-release-1').getByText('Replaced')).toBeVisible();
      await page.getByRole('button', { name: 'Put release 1 back' }).click();
      const rollback = page.getByRole('dialog');
      await rollback.getByRole('button', { name: 'Roll back' }).dblclick();
      await expect.poll(() => seen.rollbacks).toEqual([41]);
      await expect(page.getByText('Release 1 is live again.')).toBeVisible();
      await expect(page.getByTestId('website-release-1').getByText('Live now')).toBeVisible();
      await expectNoSidewaysScroll(page);

      // The published address is locked now.
      await openTab(page, 'Address & publishing');
      await expect(page.getByTestId('website-locked-address')).toHaveText(`sample-firm.sites.${BASE}`);
      await expect(page.getByLabel('Web address name')).toHaveCount(0);

      // Connect the firm's own domain.
      await page.getByRole('link', { name: 'Your own domain' }).first().click();
      await expect(page.getByText('0 of 1 used')).toBeVisible();
      await page.getByLabel('Domain', { exact: true }).fill('www.sample-firm.example.test');
      await page.getByRole('button', { name: 'Add domain' }).click();
      const card = page.getByTestId('website-domain-31');
      await expect(card.getByText('Waiting for DNS')).toBeVisible();
      await expect(card.getByText('_site-verify.www.sample-firm.example.test')).toBeVisible();
      await expect(card.getByText(`sample-firm.sites.${BASE}`)).toBeVisible();
      await expect(page.getByText('1 of 1 used')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Add domain' })).toBeDisabled();
      await card.getByRole('button', { name: 'Check DNS' }).dblclick();
      await expect.poll(() => seen.verifies).toEqual([31]);
      await expect(card.getByText('DNS confirmed')).toBeVisible();
      await expectNoSidewaysScroll(page);
      if (mobile) expect(await smallTargets(page, 'main button, main input')).toEqual([]);

      // Leads: sensitive numbers flagged, filter, resolve, erase.
      await openTab(page, 'Leads & inquiries');
      await expect(page.getByText('Sample Visitor')).toBeVisible();
      await expect(page.getByText('Sensitive numbers removed: Message')).toBeVisible();
      await page.getByRole('group', { name: 'Filter leads' }).getByRole('button', { name: 'New', exact: true }).click();
      await expect(page).toHaveURL(/tab=leads&status=new/);
      await page.getByRole('group', { name: 'Filter leads' }).getByRole('button', { name: 'All', exact: true }).click();
      await page.getByLabel('Status for Sample Visitor').selectOption('resolved');
      await expect.poll(() => seen.statusChanges).toEqual([{ id: 61, status: 'resolved' }]);
      await page.getByRole('button', { name: 'Erase message from Sample Visitor' }).click();
      await page.getByRole('dialog').getByRole('button', { name: 'Erase message' }).dblclick();
      await expect.poll(() => seen.purged).toEqual([61]);
      await expect(page.getByRole('cell', { name: 'Erased', exact: true })).toBeVisible();
      await expectNoSidewaysScroll(page);
      if (mobile) expect(await smallTargets(page, 'main button, main a[href]')).toEqual([]);

      // Turn publishing off: a reason is required and the DNS records to delete are named.
      await openTab(page, 'Address & publishing');
      await page.getByRole('button', { name: 'Turn off' }).click();
      await expect(page.getByTestId('website-teardown-domains')).toContainText('www.sample-firm.example.test');
      await page.getByLabel('Reason for turning off').fill('Moving the site to a new design');
      await page.getByRole('button', { name: 'Turn off publishing' }).dblclick();
      await expect.poll(() => seen.switchChanges.slice(1)).toEqual([{ on: false, expected_id: 71, reason: 'Moving the site to a new design' }]);
      await expect(page.getByText(/Delete the DNS records for www\.sample-firm\.example\.test/)).toBeVisible();
      await expectNoSidewaysScroll(page);
    });

    test('a company admin sees only that company’s site and leads', async ({ page }) => {
      const world = newWorld({
        role: 'client', publishingOn: true, site: siteRecord('sample-bakery', { company_id: 7, template_key: 'employer_business', status: 'published', site_host_label_locked: true, branding: { display_name: 'Sample Bakery & Café of the Northern Villages' } }),
        pages: seedPages(),
      });
      const seen = await mockApi(page, world);
      await page.goto('/companies/7/website?tab=leads');
      await expect(page.getByRole('heading', { name: 'Website', level: 1 })).toBeVisible();
      await expect(page.getByText('Sample Visitor')).toBeVisible();
      await openTab(page, 'Address & publishing');
      await expect(page.getByText('Your payroll firm turns website publishing on and off.')).toBeVisible();
      await expect.poll(() => seen.paths.length).toBeGreaterThan(1);
      expect(seen.paths.every((path) => path.includes(COMPANY_PATH))).toBe(true);
      expect(seen.paths.some((path) => path.includes('/admin/organizations/'))).toBe(false);
      await expectNoSidewaysScroll(page);

      // The preview's header always shows the business name, even beside a full menu.
      await openTab(page, 'Pages & look');
      const brand = page.getByTestId('website-preview-frame').locator('header a span.truncate').first();
      await expect(brand).toHaveText('Sample Bakery & Café of the Northern Villages');
      const width = (await brand.boundingBox())?.width ?? 0;
      expect(width, `business name is ${width}px wide`).toBeGreaterThan(80);
      await expectNoSidewaysScroll(page);
    });

    test('the leads table keeps every column, Open and Erase inside it, with ordinary and long leads', async ({ page }) => {
      test.skip(mobile, 'On a phone the table scrolls sideways past its sticky first column by design.');
      const world = newWorld({ publishingOn: true, site: siteRecord('sample-firm', { status: 'published', site_host_label_locked: true }), pages: seedPages() });
      world.submissions = [...world.submissions, LONG_LEAD];
      await mockApi(page, world);
      await page.goto('/settings/website?tab=leads');
      await expect(page.getByText('Sample Visitor With An Exceptionally Long Registered Business Contact Name')).toBeVisible();
      const fit = await page.getByTestId('website-leads-table').evaluate((table) => {
        const wrapper = table.parentElement as HTMLElement;
        const box = wrapper.getBoundingClientRect();
        const label = (element: Element) => (element.textContent ?? '').trim().slice(0, 40);
        return {
          wrapperOverflow: wrapper.scrollWidth - wrapper.clientWidth,
          overflowingCells: [...table.querySelectorAll('th, td')].filter((cell) => cell.scrollWidth > cell.clientWidth + 1).map(label),
          clippedControls: [...table.querySelectorAll('button, select')]
            .filter((control) => { const rect = control.getBoundingClientRect(); return rect.left < box.left - 0.5 || rect.right > box.right + 0.5; })
            .map((control) => control.getAttribute('aria-label') ?? label(control)),
        };
      });
      expect(fit).toEqual({ wrapperOverflow: 0, overflowingCells: [], clippedControls: [] });
      for (const who of ['Sample Visitor', 'Sample Visitor With An Exceptionally Long Registered Business Contact Name']) {
        await expect(page.getByRole('button', { name: `Open message from ${who}`, exact: true })).toBeInViewport();
        await expect(page.getByRole('button', { name: `Erase message from ${who}`, exact: true })).toBeInViewport();
      }
      await expectNoSidewaysScroll(page);
    });

    test('a firm whose plan lacks Website sees no link and sends no Website request', async ({ page }) => {
      const world = newWorld({ organizationModules: [] });
      const seen = await mockApi(page, world);
      await page.goto('/settings/website');
      await expect(page.getByText(/A website isn’t part of your firm’s plan/)).toBeVisible();
      await expect(page.getByRole('link', { name: 'Firm website' })).toHaveCount(0);
      expect(seen.paths).toEqual([]);
    });
  });
}
