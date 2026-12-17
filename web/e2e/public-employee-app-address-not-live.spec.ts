import { expect, test, type Page } from '@playwright/test';

// A company's web address is turned on but doesn't open the employee app yet:
// the Employee app page and View as say so. Set E2E_SCREENSHOT_DIR to save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 3;
const host = 'starfruit.shimizu-technology.com';

async function mockApi(page: Page, ready: boolean): Promise<void> {
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: {
        id: 2, email: 'staff@example.test', name: 'Example Administrator', role: 'super_admin', organization_id: 1, company_id: companyId,
        capabilities: ['payroll_operations', 'manage_organization', 'start_view_as'],
        company_capabilities: { [companyId]: ['manage_client_configuration', 'manage_client_administration'] },
      } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Starfruit Lane Kitchen', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith('/auth/view_as/targets')) {
      body = { clients: [{ id: '5', name: 'Sample Manager' }], employees: [], employee_site_enabled: true, employee_site_ready: ready };
    } else if (path.endsWith('/employee_app_settings')) {
      body = { data: {
        company_id: companyId, company_name: 'Starfruit Lane Kitchen',
        branding: { display_name: null, app_name: null, primary_color: null, accent_color: null, show_main_phone: true, logo: null, external_logo_url: null },
        main_phone: null, subdomain: { slug: 'starfruit', host, ready }, help_contacts: [], max_help_contacts: 5,
        logo_limits: { max_bytes: 1048576, content_types: ['image/png', 'image/webp'] },
      } };
    }
    await route.fulfill({ json: body });
  });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

for (const width of [390, 1280]) {
  test(`an address that isn't live yet says so on both staff screens at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, false);

    await page.goto(`/companies/${companyId}/employee-app`);
    const note = page.getByText(`Employees will sign in at ${host}. It isn't live yet.`);
    await expect(note).toBeVisible();
    await expect(page.getByText(`Employees sign in at ${host}.`)).toHaveCount(0);
    await expectNoSidewaysScroll(page);
    await note.scrollIntoViewIfNeeded();
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-employee-app-not-live.png` });

    await page.goto('/app/sign-in-as');
    await expect(page.getByText("The employee app can't be viewed yet: this company's web address isn't live.")).toBeVisible();
    await expect(page.getByRole('option', { name: 'Employee app' })).toHaveAttribute('disabled', '');
    await expectNoSidewaysScroll(page);
    if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/${width}-view-as-not-live.png` });
  });

  test(`a live address reads as the sign-in address at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, true);

    await page.goto(`/companies/${companyId}/employee-app`);
    await expect(page.getByText(`Employees sign in at ${host}.`)).toBeVisible();
    await page.goto('/app/sign-in-as');
    await expect(page.getByRole('option', { name: 'Sample Manager' })).toBeAttached();
    await expect(page.getByRole('option', { name: 'Employee app' })).not.toHaveAttribute('disabled');
  });
}
