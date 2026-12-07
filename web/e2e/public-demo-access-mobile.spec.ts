import { expect, test, type Page } from '@playwright/test';

// Settings → Demo access on a 390px phone, against a mocked API with
// fictional demo data: everything fits, every control is at least 44px
// tall, and the switch, add and remove work.
const longEmail = 'reviewer+harbor-finch-kitchen-manager@demo-mail-for-long-addresses.example';

type Entry = { id: number; email: string; source: 'admin_added' | 'client_invite'; added_at: string; added_by_name: string | null; has_login: boolean; also_on_server: boolean };

async function mockDemoAccess(page: Page) {
  const state = {
    only_listed_addresses: false,
    app_entries: [
      { id: 5, email: longEmail, source: 'client_invite', added_at: '2026-12-08T09:30:00Z', added_by_name: 'Avery Admin', has_login: true, also_on_server: false },
    ] as Entry[],
  };
  const summary = () => ({
    data: {
      company: { id: 14, name: 'Harbor Finch Kitchen' },
      only_listed_addresses: state.only_listed_addresses,
      switch_updated_at: null,
      server_entry_count: 1,
      server_entries: [{ email: 'reviewer+manager@demo-mail.example', has_login: false }],
      app_entries: state.app_entries,
    },
  });

  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    let status = 200;
    if (path.endsWith('/auth/me')) {
      body = { user: { id: 1, email: 'owner@example.test', name: 'Review Owner', role: 'org_admin', organization_id: 1, company_id: 1 } };
    } else if (path.endsWith('/companies')) {
      body = {
        companies: [
          { id: 1, name: 'Mobile Review Client', active: true, active_employees: 3, total_employees: 3, payroll_environment: 'live' },
          { id: 14, name: 'Harbor Finch Kitchen', active: true, active_employees: 6, total_employees: 6, payroll_environment: 'live', demo: true },
        ],
        current_company_id: 1,
        can_switch_company: true,
      };
    } else if (path.endsWith('/admin/demo_access')) {
      body = { data: { companies: [{ id: 14, name: 'Harbor Finch Kitchen', organization_name: 'Cornerstone' }] } };
    } else if (path.endsWith('/admin/demo_access/14')) {
      if (request.method() === 'PATCH') state.only_listed_addresses = request.postDataJSON().only_listed_addresses;
      body = summary();
    } else if (path.endsWith('/admin/demo_access/14/emails')) {
      const email = String(request.postDataJSON().email);
      state.app_entries = [...state.app_entries, { id: 6, email, source: 'admin_added', added_at: '2026-12-08T10:00:00Z', added_by_name: 'Review Owner', has_login: false, also_on_server: false }];
      body = summary();
      status = 201;
    } else if (/\/admin\/demo_access\/14\/emails\/\d+$/.test(path)) {
      const id = Number(path.split('/').pop());
      state.app_entries = state.app_entries.filter((entry) => entry.id !== id);
      body = summary();
    }
    await route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
  });
}

async function expectTouchTarget(page: Page, name: string, role: 'button' | 'switch' = 'button') {
  const box = await page.getByRole(role, { name }).boundingBox();
  expect(box?.height ?? 0).toBeGreaterThanOrEqual(44);
}

test('keeps Demo access usable on a 390px phone', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  await mockDemoAccess(page);

  await page.goto('/settings/demo-access');
  await expect(page.getByRole('heading', { name: 'Demo access', level: 1 })).toBeVisible();
  await expect(page.getByText(longEmail)).toBeVisible();
  await expect(page.getByText('Set on the server', { exact: true }).first()).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);

  const toggle = page.getByRole('switch', { name: 'Only allow listed addresses' });
  await expectTouchTarget(page, 'Only allow listed addresses', 'switch');
  await expectTouchTarget(page, 'Add email');
  await expectTouchTarget(page, `Remove ${longEmail}`);
  const field = await page.getByLabel('Email address').boundingBox();
  expect(field?.height ?? 0).toBeGreaterThanOrEqual(44);

  await expect(toggle).toHaveAttribute('aria-checked', 'false');
  await toggle.click();
  await expect(toggle).toHaveAttribute('aria-checked', 'true');
  await expect(page.getByText('Invites now accept only emails on the list.')).toBeVisible();

  await page.getByLabel('Email address').fill('mailto:new+login@example.org');
  await page.getByRole('button', { name: 'Add email' }).click();
  await expect(page.getByText('new+login@example.org', { exact: true })).toBeVisible();

  page.once('dialog', (dialog) => void dialog.accept());
  await page.getByRole('button', { name: `Remove ${longEmail}` }).click();
  await expect(page.getByText(longEmail, { exact: true })).toHaveCount(0);
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
});
