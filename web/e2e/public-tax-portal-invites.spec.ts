import { expect, test, type Page } from '@playwright/test';
import { mkdirSync } from 'node:fs';
import { join } from 'node:path';

// Portal invites at scale on the Tax Clients page, against a mocked API, at
// a phone and a desktop width: portal status per client, picking clients,
// the invite dialog with its preview, progress and per-client results.
// E2E_EVIDENCE_DIR saves a screenshot of each step. Every person, business
// and address here is fictional.

const VIEWPORTS = [
  { name: 'phone', width: 390, height: 844 },
  { name: 'desktop', width: 1280, height: 800 },
] as const;

type Json = Record<string, unknown>;

const portal = (status: string, invitedAt: string | null = null) => ({
  status, invited_at: invitedAt, invite_expires_at: invitedAt ? '2027-01-05T00:00:00Z' : null,
  joined_at: status === 'joined' ? '2026-12-18T00:00:00Z' : null,
});

const client = (id: number, last: string, first: string, email: string | null, portalStatus: Json): Json => ({
  id, client_type: 'individual', display_name: `${last}, ${first}`, first_name: first, last_name: last, business_name: null, email,
  phone: '(671) 555-01' + String(id).padStart(2, '0'), filing_status: 'single', system_kind: null, internal: false, archived: false,
  archived_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-10T00:00:00Z', portal: portalStatus,
});

const CLIENTS = [
  client(21, 'Aguon', 'Sample', 'sample.aguon@example.test', portal('not_invited')),
  client(22, 'Blas', 'Example', 'example.blas@example.test', portal('invited', '2026-12-20T00:00:00Z')),
  client(23, 'Cruz', 'Demo', null, portal('not_invited')),
  client(24, 'Duenas', 'Test', 'test.duenas@example.test', portal('expired', '2026-11-30T00:00:00Z')),
  client(25, 'Esteves', 'Mock', 'mock.esteves@example.test', portal('joined')),
];

const batch = (overrides: Json = {}): Json => ({
  id: 9, kind: 'bulk', state: 'running', total: 312, done: 118, sent: 104, skipped: 12, failed: 2,
  reasons: { no_email: 7, has_access: 3, invite_pending: 2, email_failed: 2 }, resend_pending: false,
  started_at: '2026-12-22T01:00:00Z', finished_at: null, stopped_reason: null, started_by: 'Front Desk', ...overrides,
});

const RESULTS = [
  { tax_client_id: 31, display_name: 'Flores, Sample', outcome: 'failed', reason: 'email_failed', at: '2026-12-22T01:02:00Z' },
  { tax_client_id: 23, display_name: 'Cruz, Demo', outcome: 'skipped', reason: 'no_email', at: '2026-12-22T01:01:00Z' },
  { tax_client_id: 22, display_name: 'Blas, Example', outcome: 'skipped', reason: 'invite_pending', at: '2026-12-22T01:01:00Z' },
  { tax_client_id: 21, display_name: 'Aguon, Sample', outcome: 'sent', template: 'new', at: '2026-12-22T01:00:30Z' },
  { tax_client_id: 26, display_name: 'Garrido, Example', outcome: 'sent', template: 'carried_over', at: '2026-12-22T01:00:40Z' },
];

interface MockState { started: Json[]; previews: Json[]; clientQueries: string[]; latest: Json | null }

async function mockApi(page: Page): Promise<MockState> {
  const state: MockState = { started: [], previews: [], clientQueries: [], latest: null };
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname.replace(/^\/api\/v1/, '');
    const method = request.method();
    const body = (): Json => (request.postData() ? JSON.parse(request.postData() as string) as Json : {});
    const json = (payload: unknown, status = 200) => route.fulfill({ status, json: payload });

    if (path === '/auth/me') {
      return json({
        user: {
          id: 3, email: 'admin@example.test', name: 'Example Admin', role: 'org_admin', organization_id: 1, organization_name: 'Example Firm',
          company_id: 7, company_name: 'Example Client', home_company_id: null, assigned_company_ids: [7],
          capabilities: ['payroll_operations', 'manage_organization'], company_capabilities: {},
        },
        roles: { staff: true, client: false, employee_links_count: 0, tax_staff: true, tax_workspace_active: true },
        entitlements: { organization_modules: ['org.tax_practice'] },
      });
    }
    if (path === '/companies') {
      return json({ companies: [{ id: 7, name: 'Example Client', organization_id: 1, active: true, pay_frequency: 'biweekly' }], current_company_id: 7, can_switch_company: false, can_manage_clients: true });
    }
    if (path === '/tax_practice/context') {
      return json({ organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' });
    }
    if (path === '/tax_practice/clients') {
      state.clientQueries.push(url.search);
      const status = url.searchParams.get('portal_status');
      const items = status ? CLIENTS.filter((item) => (item.portal as Json).status === status) : CLIENTS;
      return json({ clients: items, meta: { page: 1, per_page: 50, total: items.length } });
    }
    if (path === '/tax_practice/returns') return json({ returns: [], meta: { page: 1, per_page: 100, total: 0 } });
    if (path === '/tax_practice/portal_invite_batches/latest') return json({ batch: state.latest, readiness: { ready: true } });
    if (path === '/tax_practice/portal_invite_batches/preview') {
      state.previews.push(body());
      return json({
        preview: { total: 3, ready: 2, no_email: 1, has_access: 0, invite_pending: 0, archived: 0, internal: 0, not_found: 0 },
        readiness: { ready: true },
      });
    }
    if (path === '/tax_practice/portal_invite_batches' && method === 'POST') {
      state.started.push(body());
      state.latest = batch();
      return json({ batch: state.latest }, 202);
    }
    if (/^\/tax_practice\/portal_invite_batches\/\d+$/.test(path)) {
      return json({ batch: state.latest, results: RESULTS, meta: { page: 1, per_page: 100, total: RESULTS.length } });
    }
    return json({});
  });
  return state;
}

async function snap(page: Page, name: string, width: number, fullPage = true): Promise<void> {
  const dir = process.env.E2E_EVIDENCE_DIR;
  if (!dir) return;
  mkdirSync(dir, { recursive: true });
  // Let dialogs finish opening or closing first.
  await page.evaluate(() => Promise.all(document.getAnimations().map((animation) => animation.finished.catch(() => undefined))));
  await page.screenshot({ path: join(dir, `${name}-${width}.png`), fullPage });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Tax portal invites on a ${viewport.name}`, () => {
    test.use({ viewport: { width: viewport.width, height: viewport.height } });

    test('shows portal status, invites the picked clients and follows the results', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/clients');
      await expect(page.getByRole('heading', { name: 'Tax clients' })).toBeVisible();
      await expect(page.getByText('Invite expired Nov 30').filter({ visible: true })).toBeVisible();
      await snap(page, '1-clients-portal-status', viewport.width);

      // On a phone the tick boxes wait until somebody picks several.
      if (viewport.width === 390) await page.getByRole('button', { name: 'Pick several' }).click();
      await page.getByRole('checkbox', { name: 'Pick Aguon, Sample' }).filter({ visible: true }).check();
      await page.getByRole('checkbox', { name: 'Pick Cruz, Demo' }).filter({ visible: true }).check();
      await page.getByRole('checkbox', { name: 'Pick Duenas, Test' }).filter({ visible: true }).check();
      await expect(page.locator('p:not(.sr-only)', { hasText: '3 clients picked' })).toBeVisible();
      await snap(page, '2-clients-picked', viewport.width);

      await page.getByRole('button', { name: 'Invite to portal' }).last().click();
      const dialog = page.getByRole('dialog', { name: 'Invite to the client portal' });
      await expect(dialog.getByText('2 invites will go out.')).toBeVisible();
      await expect(dialog.getByText('Skipped: 1 has no email.')).toBeVisible();
      await snap(page, '3-invite-dialog', viewport.width, false);
      expect(state.previews.at(-1)).toEqual({ tax_client_ids: [21, 23, 24], resend_pending: false });

      await dialog.getByRole('button', { name: 'Send 2 invites' }).click();
      await expect(dialog).toBeHidden();
      await expect(page.getByRole('heading', { name: 'Sending portal invites' })).toBeVisible();
      await expect(page.getByText('118 of 312 done')).toBeVisible();
      expect(state.started[0]).toMatchObject({ tax_client_ids: [21, 23, 24], resend_pending: false });
      await snap(page, '4-progress', viewport.width);

      await page.getByRole('button', { name: 'See results' }).click();
      const results = page.getByRole('dialog', { name: 'Portal invite results' });
      await expect(results.getByText('Email didn’t go through')).toBeVisible();
      await expect(results.getByText('Sent (moved portal)')).toBeVisible();
      await snap(page, '5-results', viewport.width, false);
    });

    test('filters the list by portal status on the server', async ({ page }) => {
      const state = await mockApi(page);
      await page.goto('/tax/clients?portal=expired');
      await expect(page.getByText('Duenas, Test').filter({ visible: true })).toBeVisible();
      await expect(page.getByText('Aguon, Sample')).toHaveCount(0);
      expect(state.clientQueries.some((search) => search.includes('portal_status=expired'))).toBe(true);
      await page.getByRole('button', { name: /^Filters/ }).click();
      await snap(page, '6-portal-filter', viewport.width);
    });
  });
}
