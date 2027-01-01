import { expect, test, type Page } from '@playwright/test';

// One clear state on the client's dashboard before payroll starts, and W-4
// rows that don't read as done or as a to-do while the feature isn't needed.
// Set E2E_SCREENSHOT_DIR to save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 3;
const company = { id: companyId, name: 'Starfruit Lane Kitchen', organization_name: 'Tasa Bookkeeping', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' };

async function mockApi(page: Page, user: object, bodies: Record<string, unknown>): Promise<void> {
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

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const width of [390, 1280]) {
  test(`the client dashboard gives one state before payroll starts at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, { role: 'client', assigned_company_ids: [companyId], home_company_id: companyId }, {
      '/client/dashboard_summary': { data: { enabled: false, next_payday: { date: '2026-12-24', expected: true } } },
      '/client/reports/dashboard': { stats: { active_employees: 12, total_employees: 12, ytd_totals: { net_pay: 0, payroll_count: 0 }, recent_payrolls: [] } },
      '/client/documents': { data: [], meta: { total_count: 0 } },
      '/client/pay_periods': {
        pay_periods: [],
        open_period: { ref: '2026-12-07_2026-12-20', start_date: '2026-12-07', end_date: '2026-12-20', pay_date: '2026-12-24', client_payroll_status: 'preparing', client_state: 'not_started', pay_date_expected: true },
        meta: { current_page: 1, per_page: 100, total_count: 0, total_pages: 0, statuses: {}, sources: {}, years: [] },
      },
    });
    await page.goto('/app');
    await expect(page.getByText(/^Expected pay date .*Dec.* 24, 2026 · Not started yet$/)).toBeVisible();
    await expect(page.getByText('Tasa Bookkeeping hasn’t started this payroll yet. The pay date is set when they do.')).toBeVisible();
    await expect(page.getByText(/Being prepared/)).toHaveCount(0);
    await expect(page.getByText(/Expected/)).toHaveCount(1);
    await expectNoSidewaysScroll(page);
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-dashboard-not-started.png` });
  });

  test(`an optional W-4 reads as off and not needed at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const passed = (key: string, name: string) => ({ key, name, status: 'passed', detail: null });
    await mockApi(page, {
      role: 'super_admin', capabilities: ['payroll_operations', 'manage_organization', 'manage_employee_app_switch'],
      company_capabilities: { [companyId]: ['manage_employee_app_switch'] },
    }, {
      '/admin/employee_app_switch': { data: {
        company: { id: companyId, name: company.name, demo: false, live: true, subdomain_slug: 'starfruit' },
        switches: [
          { key: 'employee_portal_enabled', label: 'Employee app', description: 'Employees can sign up and sign in.', on: true, open_today: true, feature: false, blocked_by: [] },
          { key: 'employee_portal.features.tax_forms', label: 'Tax forms', description: 'Employees can view their posted W-2GU copies.', on: true, open_today: true, feature: true, blocked_by: [] },
          { key: 'employee_portal.features.w4_requests', label: 'Self-service Form W-4', description: 'Employees can complete and sign a new Form W-4 in the employee app.', on: false, open_today: false, feature: true, blocked_by: ['w4_digital'] },
        ],
        stays_off: [],
        readiness: {
          checked_at: '2026-12-17T01:00:00Z', checks: [passed('company', 'Active client')], counsel_checks: { terms: passed('terms', 'Terms'), consent: passed('consent', 'Consent') }, switch_checks: {},
          w4_checks: [{ key: 'w4_digital', name: 'Digital W-4 is on', status: 'failed', detail: 'Turn on Digital W-4 for this company in Modules.' }],
          observed: { reported: true, fresh: true, verified: true, observed_at: '2026-12-17T00:59:00Z', revision: 'abc', rls_guard_mode: 'raise',
            rls_runtime_role_verified: true, rls_kill_switch_bypass: false, dependencies_healthy: true, answered_health_check: true, health_check_configured: true },
          database: { phase: 'enforced', enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 }, early_access: null,
        },
        early_access: { name: 'Demo early access', can_set: false, max_days: 30, max_companies: 2, demo_companies: [], windows: [] },
      } },
    });
    await page.goto(`/companies/${companyId}/employee-app/switch`);
    await page.getByText('Everything Payroll checks').click();
    const check = page.getByRole('listitem').filter({ hasText: 'Not needed while Self-service Form W-4 is off.' });
    await expect(check.getByText('To use it later, turn on Digital W-4 for this company in Modules first.')).toBeVisible();
    const row = page.getByText("Not needed for this client. To use it later, turn on Digital W-4 in Modules first. It's off now.");
    await expect(row).toBeVisible();
    await expect(page.getByText('Digital W-4 is on', { exact: false })).toHaveCount(0);
    await expectNoSidewaysScroll(page);
    await check.scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-w4-checklist.png` });
    await row.scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-w4-switch.png` });
  });
}
