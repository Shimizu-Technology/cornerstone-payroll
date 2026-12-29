import { expect, test, type Page } from '@playwright/test';

// Turning on the employee app for a company with no Help contact asks for one: a nudge with a
// link to set one up, never a block. At 390px and 1280px, every call mocked with fictional data.
// Set E2E_SCREENSHOT_DIR to save screenshots; set E2E_BEFORE=1 to only take them.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const before = process.env.E2E_BEFORE === '1';
const companyId = 3;
const company = { id: companyId, name: 'Starfruit Lane Kitchen', organization_name: 'Tasa Bookkeeping', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' };
const passed = (key: string, name: string) => ({ key, name, status: 'passed', detail: null });

async function mockApi(page: Page, helpContacts: unknown[], blocked = false): Promise<void> {
  const missing = [
    { key: 'subdomain', name: 'Company address', status: 'failed', detail: 'Set the company web address before turning on the employee app.' },
    { key: 'rls_guard', name: 'Company isolation', status: 'failed', detail: null },
  ];
  const user = {
    role: 'super_admin', capabilities: ['payroll_operations', 'manage_organization', 'manage_employee_app_switch', 'manage_client_administration'],
    company_capabilities: { [companyId]: ['manage_employee_app_switch', 'manage_client_administration'] },
  };
  const bodies: Record<string, unknown> = {
    '/admin/employee_app_settings': { data: { help_contacts: helpContacts, max_help_contacts: 3 } },
    '/admin/employee_app_switch': { data: {
      company: { id: companyId, name: company.name, demo: true, live: false, subdomain_slug: 'starfruit' },
      switches: [
        { key: 'employee_portal_enabled', label: 'Employee app', description: 'Employees can sign up and sign in.', on: false, open_today: false, feature: false, blocked_by: blocked ? missing.map(check => check.key) : [] },
      ],
      stays_off: [],
      readiness: {
        checked_at: '2026-12-27T01:00:00Z', checks: [passed('company', 'Active client'), ...(blocked ? missing : [])], counsel_checks: { terms: passed('terms', 'Terms'), consent: passed('consent', 'Consent') }, switch_checks: {},
        w4_checks: [],
        observed: { reported: true, fresh: true, verified: true, observed_at: '2026-12-27T00:59:00Z', revision: 'abc', rls_guard_mode: 'raise',
          rls_runtime_role_verified: true, rls_kill_switch_bypass: false, dependencies_healthy: true, answered_health_check: true, health_check_configured: true },
        database: { phase: 'enforced', enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 }, early_access: null,
      },
      early_access: { name: 'Demo early access', can_set: false, max_days: 30, max_companies: 2, demo_companies: [], windows: [] },
    } },
  };
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    const key = Object.keys(bodies).find((suffix) => path.endsWith(suffix));
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) body = { user: { id: 2, email: 'user@example.test', name: 'Sample Person', organization_id: 1, company_id: companyId, ...user } };
    else if (path.endsWith('/companies')) body = { companies: [company], current_company_id: companyId, can_switch_company: false };
    else if (key) body = bodies[key];
    await route.fulfill({ json: body });
  });
}

for (const width of [390, 1280]) {
  test(`readiness checks direct firm and platform fixes to the right people at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    await mockApi(page, [], true);
    await page.goto(`/companies/${companyId}/employee-app/switch`);
    const summary = page.getByRole('region', { name: /2 things to fix/ });
    await expect(summary).toBeVisible();
    if (!before) {
      await expect(summary).toContainText('Tasa Bookkeeping fixes this.');
      await expect(page.getByRole('main')).not.toContainText('Cornerstone fixes');
      await expect(summary).toContainText('Ask the firm admin who handles employee app setup for this company.');
      await expect(summary.locator('a[href^="tel:"]')).toHaveCount(0);
      await expect(summary.getByRole('link', { name: 'support@shimizu-technology.com' })).toHaveAttribute('href', 'mailto:support@shimizu-technology.com');
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    }
    if (screenshotDir) {
      await summary.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-staff-readiness.png` });
    }
  });

  test(`turning on the employee app asks for a Help contact at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, []);
    await page.goto(`/companies/${companyId}/employee-app/switch`);
    await page.getByRole('button', { name: 'Turn on' }).first().click();
    const dialog = page.getByRole('dialog');
    await expect(dialog).toBeVisible();
    if (!before) {
      const nudge = dialog.getByTestId('help-contact-nudge');
      await expect(nudge).toContainText('Add a Help contact too');
      await expect(nudge).toContainText('You can still turn the app on now.');
      await expect(nudge.getByRole('link', { name: 'Set up Help contacts' })).toHaveAttribute('href', `/companies/${companyId}/employee-app`);
      // A nudge, not a block: with a reason typed, Turn on still works.
      await dialog.getByRole('textbox').fill('Opening the app for the demo company');
      await expect(dialog.getByRole('button', { name: 'Turn on' })).toBeEnabled();
    }
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${before ? 'before' : 'after'}-${width}-staff-switch-help-nudge.png` });
  });
}

test('no nudge once a Help contact is set', async ({ page }) => {
  await mockApi(page, [{ name: 'Mara Quitugua', role: 'Office manager', phone: '(671) 555-0120', email: 'mara@example.com', text_ok: true }]);
  await page.goto(`/companies/${companyId}/employee-app/switch`);
  const settings = page.waitForResponse((response) => response.url().includes('/admin/employee_app_settings'));
  await page.getByRole('button', { name: 'Turn on' }).first().click();
  await expect(page.getByRole('dialog')).toBeVisible();
  await settings;
  await expect(page.getByTestId('help-contact-nudge')).toHaveCount(0);
});
