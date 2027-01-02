import { expect, test, type Page, type Route } from '@playwright/test';
import { clientReturn, NOTHING_TO_DO } from '../src/test-support/tax-client-return';
import type { TaxPortalReturn } from '../src/services/tax-portal';

// Phase 3 Journey J1 (#990), at 390px and 1280px: a Tax admin invites a
// taxpayer and a spouse with recorded authority; the taxpayer accepts on the
// firm's branded portal host, sees the empty state, then a published return
// with its progress, can't upload while documents are off, uploads a phone
// photo (pending, then clean) and downloads it, switches profiles, finds the
// switch back to Payroll, ends someone else's access, and loses a profile the
// firm revoked. A view-only link sees no controls that change anything.
//
// The API is mocked; every person, firm and address is fictional. The portal
// host is simulated on localhost with ?portalHost= (development only).

type Json = Record<string, unknown>;

const PORTAL_HOST = 'sample-firm.portal.example.test';
const FILE_HOST = 'https://files.example.test';
const TOKEN = 'f'.repeat(64);
const EMAIL_RELEASED = { held: false, released: true, reason: 'released' };
const EMAIL_HELD = { held: true, released: false, reason: 'env_unset' };
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  { name: 'desktop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const widths = await page.evaluate(() => ({ scroll: document.documentElement.scrollWidth, inner: window.innerWidth }));
  expect(widths.scroll, `page is ${widths.scroll}px wide in a ${widths.inner}px window`).toBeLessThanOrEqual(widths.inner);
}

async function expectTouchTarget(page: Page, locator: ReturnType<Page['locator']>): Promise<void> {
  const box = await locator.boundingBox();
  expect(box?.height ?? 0).toBeGreaterThanOrEqual(44);
}

// ── Staff: Staff Portal Access ─────────────────────────────────────────────

const clientDetail = {
  id: 11, client_type: 'individual', display_name: 'Sample Taxpayer', first_name: 'Sample', last_name: 'Taxpayer', business_name: null,
  email: 'sample.taxpayer@example.test', phone: null, filing_status: 'married_filing_jointly', system_kind: null, internal: false,
  archived: false, archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-02T00:00:00Z', date_of_birth: null,
  has_date_of_birth: false, spouse_name: 'Sample Spouse', spouse_dob: null, has_spouse_dob: false, mailing_address: null,
  notification_preference: 'email', has_tax_returns: true, is_new_client: false, has_prior_year_return: true, changes_from_prior_year: null,
  denied_eic_actc: false, denied_eic_actc_year: null, has_crypto_transactions: false, other_income: null, comments: null,
  wants_direct_deposit: false, bank_account_type: null, bank_routing_number: null, bank_account_number: null, has_bank_details: false,
  legacy_source_id: null, contacts: [], dependents: [], service_types: [],
};

function staffLink(overrides: Json): Json {
  return {
    tax_client_id: 11, status: 'invited', notification_preference: 'email', authority_document_id: null, tax_return_consent_id: null,
    authorization_notes: null, user_id: null, invited_by_id: 3, invited_at: '2026-12-10T00:00:00Z', invite_expires_at: '2026-12-24T00:00:00Z',
    invite_expired: false, accepted_at: null, revoked_at: null, revoked_by_id: null, revocation_reason: null, ...overrides,
  };
}

async function mockStaffApi(page: Page, options: { emailHold?: Json } = {}) {
  const emailHold = options.emailHold ?? EMAIL_RELEASED;
  const state = { links: [] as Json[], invitations: [] as Json[], revoked: [] as number[] };
  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body });
    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'admin@example.test', name: 'Avery Admin', role: 'org_admin', organization_id: 1, organization_name: 'Sample Tax Firm',
          company_id: 7, company_name: 'Sample Client', home_company_id: null, assigned_company_ids: [7], capabilities: ['payroll_operations'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') return json({ companies: [{ id: 7, name: 'Sample Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    if (path === '/tax_practice/context') return json({ organization_id: 1, organization_name: 'Sample Tax Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin', client_portal_active: true });
    if (path === '/tax_practice/staff_members') return json({ staff_members: [{ id: 3, name: 'Avery Admin', tax_role: 'admin' }] });
    if (path === '/tax_practice/notifications') return json({ notifications: [], meta: { page: 1, per_page: 50, total: 0 } });
    if (path === '/tax_practice/clients/11') return json({ client: clientDetail });
    if (path === '/tax_practice/returns') return json({ returns: [{ id: 71, tax_client_id: 11, tax_year: 2026, return_type: 'individual', form_type: '1040' }], meta: { page: 1, per_page: 100, total: 1 } });
    if (path === '/tax_practice/returns/71/documents') {
      return json({ documents: [{ id: 601, tax_return_id: 71, filename: 'signed-form-2848.pdf', category: 'other', downloadable: true, scan_status: 'clean' }], meta: { per_page: 100, next_after_id: null } });
    }
    if (path === '/tax_practice/clients/11/consents') return json({ consents: [], meta: { per_page: 100, next_after_id: null } });
    if (path === '/tax_practice/clients/11/portal_access') return json({ links: state.links, email_hold: emailHold });
    if (path === '/tax_practice/clients/11/portal_access/invitations' && request.method() === 'POST') {
      const invitation = (request.postDataJSON() as { invitation: Json }).invitation;
      state.invitations.push(invitation);
      const link = staffLink({
        id: 20 + state.links.length, relationship: invitation.relationship, invited_email: invitation.invited_email,
        authorization_basis: invitation.authorization_basis ?? 'self', authority_document_id: invitation.authority_document_id ?? null,
      });
      state.links.push(link);
      return json({ link, invite_token: TOKEN, invite_url: `https://${PORTAL_HOST}/invite#token=${TOKEN}`, email_hold: emailHold }, 201);
    }
    const revoke = /^\/tax_practice\/clients\/11\/portal_access\/(\d+)\/revoke$/.exec(path);
    if (revoke && request.method() === 'POST') {
      const id = Number(revoke[1]);
      state.revoked.push(id);
      state.links = state.links.map((link) => (link.id === id ? { ...link, status: 'revoked', revoked_at: '2026-12-11T00:00:00Z' } : link));
      return json({ link: state.links.find((link) => link.id === id) });
    }
    return json({ error: 'Not mocked' }, 404);
  });
  return state;
}

// ── Portal ─────────────────────────────────────────────────────────────────

function portalLink(id: number, relationship: string, basis: string): Json {
  return {
    id, organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}`,
    tax_client_id: 100 + id, relationship, authorization_basis: basis, notification_preference: 'email', accepted_at: '2026-12-10T00:00:00Z',
  };
}

const SELF = portalLink(11, 'self', 'self');
const SPOUSE = portalLink(12, 'spouse', 'joint_return_spouse');
const VIEW_ONLY = portalLink(13, 'parent', 'form_8821');

function portalReturn(documentsEnabled: boolean, documentsReceived: boolean, viewOnly: boolean): TaxPortalReturn {
  if (documentsReceived) {
    return clientReturn({
      headline: 'We got what you sent', line: `We’re looking it over. If we need anything else, it will show here. ${NOTHING_TO_DO}`,
      action_needed: false, papers_needed: null,
    });
  }
  if (viewOnly) return clientReturn({ headline: 'We’re waiting for papers', line: NOTHING_TO_DO });
  return clientReturn(documentsEnabled ? {} : { documents_enabled: false, line: 'Bring them to our office, or call us.' });
}

async function mockPortalApi(page: Page, options: { links?: Json[]; role?: string; inviteReplaced?: boolean } = {}) {
  const state = {
    links: options.links ?? [SELF, SPOUSE],
    published: false,
    documentsEnabled: false,
    documents: [] as Json[],
    scanChecks: 0,
    revokedLinks: [] as number[],
    accessRevoked: [] as number[],
    redeemed: [] as string[],
    uploads: [] as string[],
    contextRequests: [] as string[],
  };
  await page.route(`${FILE_HOST}/**`, (route) => route.fulfill({
    status: 200, body: '%PDF-1.4\n%sample\n', headers: { 'Content-Type': 'application/pdf', 'Content-Disposition': 'attachment; filename="photo-of-w2.jpg"' },
  }));
  await page.route('**/api/v1/**', async (route: Route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const linkId = Number(url.searchParams.get('link_id')) || null;
    const json = (body: unknown, status = 200) => route.fulfill({ status, json: body, headers: { 'Cache-Control': 'private, no-store' } });
    if (path.startsWith('/tax_portal/') || path === '/auth/me') {
      // The portal never calls a Payroll route.
    } else if (path !== '/public/tax_portal_branding') {
      return json({ error: 'Forbidden on a portal host' }, 403);
    }

    if (path === '/public/tax_portal_branding') {
      return url.searchParams.get('host') === PORTAL_HOST ? json({ name: 'Sample Tax Firm', portal_host_label: 'sample-firm' }) : route.fulfill({ status: 404 });
    }
    if (path === '/auth/me') {
      return json({
        user: { id: 5, email: 'sample.taxpayer@example.test', name: 'Sample Taxpayer', role: options.role ?? 'client' },
        roles: { tax_client: true, tax_client_links_count: state.links.length },
        tax_portal_workspaces: [{ organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}`, links_count: state.links.length }],
      });
    }
    if (path === '/tax_portal/invitations/redeem') {
      state.redeemed.push(String((request.postDataJSON() as Json).token));
      if (options.inviteReplaced) return json({ error: 'This invitation was replaced by a newer one', code: 'portal_invite_replaced' }, 404);
      return json({ link: SELF, user: { id: 5 } }, 201);
    }
    if (path === '/tax_portal/context') {
      state.contextRequests.push(String(linkId));
      const active = state.links.filter((link) => !state.revokedLinks.includes(link.id as number));
      const chosen = linkId ? active.find((link) => link.id === linkId) : active[0];
      if (!chosen) return json({ error: 'Not found' }, 404);
      return json({
        user: { id: 5, email: 'sample.taxpayer@example.test', name: 'Sample Taxpayer', role: options.role ?? 'client' },
        organization: { id: 1, name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: `https://${PORTAL_HOST}` },
        active_link: chosen, links: active,
      });
    }
    if (path === '/tax_portal/returns') return json({ returns: state.published && linkId !== 12 ? [portalReturn(state.documentsEnabled, state.documents.length > 0, linkId === 13)] : [] });
    if (path === '/tax_portal/returns/71') return json({ return: portalReturn(state.documentsEnabled, state.documents.length > 0, linkId === 13) });
    if (path === '/tax_portal/returns/71/documents' && request.method() === 'GET') {
      // The virus check finishes on the second look after an upload.
      if (state.documents.some((doc) => doc.scan_status === 'pending') && ++state.scanChecks >= 2) {
        state.documents = state.documents.map((doc) => ({ ...doc, scan_status: 'clean', downloadable: true }));
      }
      return json({ documents: state.documents, meta: { truncated: false } });
    }
    if (path === '/tax_portal/returns/71/documents' && request.method() === 'POST') {
      if (!state.documentsEnabled) return json({ error: 'Document uploads are turned off for this return', code: 'documents_upload_disabled' }, 403);
      state.uploads.push(request.headers()['content-type'] ?? '');
      const doc = {
        id: 801, tax_return_id: 71, category: 'w2', filename: 'photo-of-w2.jpg', content_type: 'image/jpeg', byte_size: 4096,
        scan_status: 'pending', downloadable: false, upload_source: 'portal', uploaded_by_you: true, created_at: '2026-12-11T00:00:00Z',
      };
      state.scanChecks = 0;
      state.documents = [doc];
      return json({ document: doc }, 201);
    }
    if (path === '/tax_portal/returns/71/documents/801/download') {
      return json({ url: `${FILE_HOST}/signed/photo-of-w2`, disposition: 'attachment', expires_in: 60, expires_at: '2026-12-11T00:01:00Z' });
    }
    if (path === '/tax_portal/consents') return json({ consents: [], consent_forms: [] });
    if (path === '/tax_portal/account_links') {
      const viewOnly = state.links.find((link) => link.id === linkId)?.authorization_basis === 'form_8821';
      const others = viewOnly ? [] : [{
        id: 14, relationship: 'authorized_representative', authorization_basis: 'form_2848_poa', status: state.accessRevoked.includes(14) ? 'revoked' : 'active',
        email: 's***r@example.test', current: false, invited_at: '2026-12-05T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-06T00:00:00Z',
        revoked_at: state.accessRevoked.includes(14) ? '2026-12-11T00:00:00Z' : null, can_revoke: !state.accessRevoked.includes(14),
      }];
      return json({
        can_manage_links: !viewOnly,
        links: [{ id: linkId, relationship: viewOnly ? 'parent' : 'self', authorization_basis: viewOnly ? 'form_8821' : 'self', status: 'active', email: 's***r@example.test', current: true, invited_at: '2026-12-01T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-01T00:00:00Z', revoked_at: null, can_revoke: false }, ...others],
      });
    }
    if (path === '/tax_portal/account_links/14/revoke') {
      state.accessRevoked.push(14);
      return json({ link: { id: 14, relationship: 'authorized_representative', authorization_basis: 'form_2848_poa', status: 'revoked', email: 's***r@example.test', current: false, invited_at: '2026-12-05T00:00:00Z', invite_expires_at: null, accepted_at: '2026-12-06T00:00:00Z', revoked_at: '2026-12-11T00:00:00Z', can_revoke: false } });
    }
    if (path === '/tax_portal/preferences') return json({ preferences: { link_id: linkId, notification_preference: 'email', options: ['email', 'none'], editable: false } });
    return json({ error: 'Not mocked' }, 404);
  });
  return state;
}

async function openMenuOnPhone(page: Page, mobile: boolean): Promise<void> {
  if (!mobile) return;
  const toggle = page.getByRole('button', { name: 'Menu' });
  if (await toggle.getAttribute('aria-expanded') !== 'true') await toggle.click();
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Phase 3 J1 at ${viewport.width}px (${name})`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile });

    test('a Tax admin invites the taxpayer and a spouse with recorded authority, then ends access', async ({ page }) => {
      const state = await mockStaffApi(page);
      await page.goto('/tax/clients/11/portal');
      await expect(page.getByRole('heading', { name: 'Portal access' })).toBeVisible();
      await expect(page.getByText('Nobody has portal access to this client yet.')).toBeVisible();
      await expectNoSidewaysScroll(page);

      await page.getByRole('button', { name: 'Invite someone' }).click();
      let dialog = page.getByRole('dialog', { name: 'Invite to the tax portal' });
      await dialog.getByLabel('Their email').fill('sample.taxpayer@example.test');
      await dialog.getByRole('button', { name: 'Create invitation' }).click();
      const ready = page.getByRole('dialog', { name: 'Invitation ready' });
      await expect(ready.getByLabel('Invitation link')).toHaveValue(`https://${PORTAL_HOST}/invite#token=${TOKEN}`);
      await expectNoSidewaysScroll(page);
      await ready.getByRole('button', { name: 'Done' }).click();

      // A spouse needs a recorded reason before an invitation is created.
      await page.getByRole('button', { name: 'Invite someone' }).click();
      dialog = page.getByRole('dialog', { name: 'Invite to the tax portal' });
      await dialog.getByLabel('Who is this?').selectOption('spouse');
      await dialog.getByLabel('Their email').fill('sample.spouse@example.test');
      await dialog.getByRole('button', { name: 'Create invitation' }).click();
      await expect(dialog.getByText('Choose why this person is allowed access.')).toBeVisible();
      await dialog.getByLabel('Why are they allowed access?').selectOption('form_2848_poa');
      await dialog.getByRole('button', { name: 'Create invitation' }).click();
      await expect(dialog.getByText('Choose the signed authority document.')).toBeVisible();
      await dialog.getByLabel('Signed authority document').selectOption('601');
      await dialog.getByRole('button', { name: 'Create invitation' }).click();
      await expect(page.getByRole('dialog', { name: 'Invitation ready' })).toBeVisible();
      await expect.poll(() => state.invitations).toEqual([
        { relationship: 'self', invited_email: 'sample.taxpayer@example.test' },
        { relationship: 'spouse', invited_email: 'sample.spouse@example.test', authorization_basis: 'form_2848_poa', authority_document_id: 601 },
      ]);
      await page.getByRole('dialog', { name: 'Invitation ready' }).getByRole('button', { name: 'Done' }).click();

      const spouseRow = page.getByRole('listitem').filter({ hasText: 'sample.spouse@example.test' });
      await expect(spouseRow.getByText('Why they’re allowed: Power of attorney (Form 2848)')).toBeVisible();
      await spouseRow.getByRole('button', { name: 'Cancel invitation' }).click();
      await page.getByRole('dialog').getByRole('button', { name: 'Cancel invitation' }).click();
      await expect.poll(() => state.revoked).toEqual([21]);
      await expect(spouseRow.getByText('Access ended')).toBeVisible();
      await expectNoSidewaysScroll(page);
    });

    test('a Tax admin sees that client emails are on hold, including on a new invitation', async ({ page }) => {
      const state = await mockStaffApi(page, { emailHold: EMAIL_HELD });
      await page.goto('/tax/clients/11/portal');
      await expect(page.getByRole('heading', { name: 'Portal access' })).toBeVisible();
      const notice = page.getByRole('status').filter({ hasText: 'Client emails are on hold for this firm.' });
      await expect(notice).toBeVisible();
      await expect(notice).toContainText('An invitation you create here is a link you send yourself.');
      await expectNoSidewaysScroll(page);
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/portal-access-held-${viewport.width}px.png`, fullPage: true });

      await page.getByRole('button', { name: 'Invite someone' }).click();
      const dialog = page.getByRole('dialog', { name: 'Invite to the tax portal' });
      await dialog.getByLabel('Their email').fill('sample.taxpayer@example.test');
      await dialog.getByRole('button', { name: 'Create invitation' }).click();
      const ready = page.getByRole('dialog', { name: 'Invitation ready' });
      await expect(ready.getByText('Client emails are on hold for this firm, so the portal didn’t email this invitation.')).toBeVisible();
      await expect(ready.getByLabel('Invitation link')).toHaveValue(`https://${PORTAL_HOST}/invite#token=${TOKEN}`);
      await expectNoSidewaysScroll(page);
      expect(state.invitations).toEqual([{ relationship: 'self', invited_email: 'sample.taxpayer@example.test' }]);
    });

    test('the taxpayer accepts, follows a return, uploads from the phone, switches profiles and loses a revoked one', async ({ page }) => {
      const state = await mockPortalApi(page);
      await page.goto(`/invite?portalHost=${PORTAL_HOST}#token=${TOKEN}`);
      await expect(page.getByText('Sample Tax Firm').first()).toBeVisible();
      await page.getByRole('button', { name: 'Accept invitation' }).click();
      await expect.poll(() => state.redeemed).toEqual([TOKEN]);
      await expect(page).toHaveURL(/\/returns\?profile=11$/);

      // Nothing is published yet.
      await expect(page.getByRole('heading', { name: 'No returns to show yet' })).toBeVisible();
      await expectNoSidewaysScroll(page);

      // The firm publishes the return with documents turned off: read only.
      state.published = true;
      await page.reload();
      // One return still open: it opens by itself, and the list stays one tap away.
      await expect(page).toHaveURL(/\/returns\/71\?profile=11$/);
      await expect(page.getByRole('heading', { level: 1, name: 'We need papers from you' })).toBeVisible();
      const progress = page.getByRole('list', { name: 'Where your return is' });
      await expect(progress.getByRole('listitem')).toHaveCount(4);
      await expect(progress.locator('[aria-current="step"]')).toContainText('Papers');
      await expect(page.getByText('Bring them to our office, or call us.')).toBeVisible();
      await expect(page.getByRole('button', { name: /^Send/ })).toHaveCount(0);
      await expectNoSidewaysScroll(page);

      // Documents turned on: a photo of the paper, checked for viruses, then downloadable.
      state.documentsEnabled = true;
      await page.reload();
      await expect(page).toHaveURL(/\/returns\/71\?profile=11$/);
      const start = page.getByRole('button', { name: 'Send a paper' });
      await expectTouchTarget(page, start);
      const chooser = page.waitForEvent('filechooser');
      await start.click();
      await (await chooser).setFiles({ name: 'photo-of-w2.jpg', mimeType: 'image/jpeg', buffer: Buffer.from('synthetic image') });
      await page.getByLabel('What is it?').selectOption('w2');
      const send = page.getByRole('button', { name: 'Send it' });
      await expectTouchTarget(page, send);
      await send.click();
      await expect.poll(() => state.uploads.length).toBe(1);
      expect(state.uploads[0]).toContain('multipart/form-data');
      await expect(page.getByRole('heading', { level: 1, name: 'We got what you sent' })).toBeVisible();
      await expect(page.getByText('Thanks, we got “photo-of-w2.jpg”. If there’s a problem with the file, it will say so here.')).toBeVisible();
      const row = page.getByRole('listitem').filter({ hasText: 'photo-of-w2.jpg' });
      await expect(row.getByText(/We’re checking this file for viruses/)).toBeVisible();
      await expect(row.getByRole('button', { name: 'Download photo-of-w2.jpg' })).toHaveCount(0);
      await expect(row.getByRole('button', { name: /^Download/ })).toBeVisible({ timeout: 20_000 });
      const download = page.waitForEvent('download');
      await row.getByRole('button', { name: 'Download photo-of-w2.jpg' }).click();
      expect((await download).suggestedFilename()).toBe('photo-of-w2.jpg');
      await expectNoSidewaysScroll(page);

      // Switch to the spouse's profile and back; the choice survives a reload.
      await openMenuOnPhone(page, mobile);
      await page.getByRole('combobox', { name: 'Taxes for' }).selectOption({ label: 'Your spouse’s taxes' });
      await expect(page).toHaveURL(/\/returns\?profile=12$/);
      await expect(page.getByRole('heading', { name: 'No returns to show yet' })).toBeVisible();
      await page.reload();
      await expect(page).toHaveURL(/\/returns\?profile=12$/);
      await expect.poll(() => state.contextRequests.at(-1)).toBe('12');
      await page.goBack();
      await expect(page).toHaveURL(/\/returns\/71\?profile=11$/);

      // A dual Payroll and tax sign-in can switch back to Payroll.
      await openMenuOnPhone(page, mobile);
      if (!mobile) await page.getByText('Switch workspace', { exact: true }).click();
      const payroll = page.getByRole('navigation', { name: 'Switch workspace' }).getByRole('link', { name: 'Payroll' });
      await expect(payroll).toBeVisible();
      await expect(payroll).toHaveAttribute('href', /\/app$/);

      // End a representative's access to this profile.
      await page.goto(`/consents?profile=11`);
      const representative = page.getByRole('listitem').filter({ hasText: 'Authorized representative' });
      await representative.getByRole('button', { name: 'End access' }).click();
      await page.getByRole('dialog').getByRole('button', { name: 'End access' }).click();
      await expect.poll(() => state.accessRevoked).toEqual([14]);
      await expect(page.getByText(/Access ended for authorized representative/)).toBeVisible();
      await expect(page.getByRole('listitem').filter({ hasText: 'You (you)' }).getByRole('button')).toHaveCount(0);
      await expectNoSidewaysScroll(page);

      // The firm revokes the spouse link: the next request for it is a 404 and the first profile opens instead.
      state.revokedLinks.push(12);
      await page.goto('/returns?profile=12');
      // Their own profile opens instead, on the one return that is still open, and the notice stays.
      await expect(page).toHaveURL(/\/returns\/71\?profile=11$/);
      await expect(page.getByText(/That profile isn’t available anymore/)).toBeVisible();
    });

    test('an invitation link replaced by a newer one points the client to the newest email', async ({ page }) => {
      const state = await mockPortalApi(page, { inviteReplaced: true });
      await page.goto(`/invite?portalHost=${PORTAL_HOST}#token=${TOKEN}`);
      await page.getByRole('button', { name: 'Accept invitation' }).click();
      await expect.poll(() => state.redeemed).toEqual([TOKEN]);
      await expect(page.getByRole('alert')).toContainText('replaced by a newer invitation');
      await expect(page.getByRole('alert')).toContainText('Check your email for the latest invitation');
      await expect(page.getByText(/has expired, was already used/)).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Accept invitation' })).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/invite-replaced-${viewport.width}px.png`, fullPage: true });
    });

    test('a view-only link sees returns and consents with nothing it could change', async ({ page }) => {
      const state = await mockPortalApi(page, { links: [VIEW_ONLY], role: 'tax_client' });
      state.published = true;
      state.documentsEnabled = true;
      await page.goto(`/returns/71?profile=13&portalHost=${PORTAL_HOST}`);
      await expect(page.getByText(/Only the taxpayer can send papers, sign or share\./)).toBeVisible();
      await expect(page.getByRole('heading', { level: 1, name: 'We’re waiting for papers' })).toBeVisible();
      await expect(page.getByRole('button', { name: /^Send/ })).toHaveCount(0);
      await expect(page.getByRole('link', { name: 'Share with someone' })).toHaveCount(0);
      await expect(page.getByRole('link', { name: 'Payroll' })).toHaveCount(0);

      await page.goto('/consents?profile=13');
      await expect(page.getByText(/Only the taxpayer can sign, revoke or change who has access/)).toBeVisible();
      await expect(page.getByRole('button', { name: 'End access' })).toHaveCount(0);
      await expect(page.getByRole('link', { name: /Read and decide/ })).toHaveCount(0);
      await expectNoSidewaysScroll(page);
    });
  });
}
