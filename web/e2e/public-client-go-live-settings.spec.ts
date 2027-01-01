import { expect, test, type Page } from '@playwright/test';
import { openPart } from './helpers/operating-profile';

// Going live with a restaurant that uses no time tracking and no W-4: How this
// client runs confirms a save in view, and the employee app pages agree with it.
// Set E2E_SCREENSHOT_DIR to save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 3;
const entry = { storage: 'option', what: 'What it does.', example: 'Example.', effect: 'Effect.', requires: [] };
const catalog = [
  { ...entry, id: 'tips.default', label: 'Tips default', section: 'intake', type: 'enum', default: 'paid_in_check', allowed: ['paid_in_check', 'already_paid_out'] },
  { ...entry, id: 'subdomain_enabled', label: 'Company web address for the employee app', section: 'platform', type: 'boolean',
    default: false, allowed: [true, false], locked_until_milestone: 4, managed_by_employee_app_switch: true },
  { ...entry, id: 'time_module_enabled', label: 'Built-in time tracking module enabled', section: 'platform', type: 'boolean',
    default: false, allowed: [true, false], locked_until_milestone: 6 },
];
const version = (number: number, tips: string, effectiveOn = '2026-12-06') => ({
  id: number, version: number, effective_on: effectiveOn, ends_on: null, persisted: true, reason: null, offering: 'payroll_service',
  hours_source: 'manual', intake_adapter: null, client_portal_enabled: true, employee_portal_enabled: true,
  options: { tips: { default: tips }, subdomain_enabled: true },
});
const profile = (current: ReturnType<typeof version>, dates: string[]) => ({
  client_name: 'Starfruit Lane Kitchen', as_of: '2026-12-12', lock_version: current.version, effective: current, history: [current],
  catalog, editable_keys: ['tips.default'], locked_keys: ['subdomain_enabled', 'time_module_enabled'],
  available_effective_dates: dates, offering_presets: {}, connected_source_active: false,
});
const passed = (key: string) => ({ key, name: key, status: 'passed', detail: null });
const switchRow = (key: string, label: string, on: boolean, feature: boolean, blockedBy: string[] = []) =>
  ({ key, label, description: `${label}.`, on, open_today: on, feature, blocked_by: blockedBy });

async function mockApi(page: Page, appOn = false) {
  let current = version(1, 'paid_in_check', '2026-11-22');
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: {
        id: 2, email: 'staff@example.test', name: 'Example Administrator', role: 'org_admin', organization_id: 1, company_id: companyId,
        capabilities: ['payroll_operations', 'manage_organization', 'manage_employee_app_switch'],
        company_capabilities: { [companyId]: ['manage_client_configuration', 'manage_client_administration'] },
      } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Starfruit Lane Kitchen', pay_frequency: 'biweekly', active: true, payroll_environment: 'live',
        employee_app_switch_eligible: true }], current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith('/operating_profile')) {
      if (request.method() === 'PATCH') {
        current = version(2, request.postDataJSON().changes['tips.default']);
        // The new version starts the only draft period, so no date is left for another change.
        body = { ...profile(current, []), saved: current };
      } else {
        body = profile(current, current.version === 1 ? ['2026-12-06'] : []);
      }
    } else if (path.endsWith('/module_switches')) {
      body = { guam_today: '2026-12-12', practice_copy: false, modules: [] };
    } else if (path.endsWith('/employee_app_switch')) {
      body = { data: {
        company: { id: companyId, name: 'Starfruit Lane Kitchen', demo: false, live: true, subdomain_slug: 'starfruit' },
        switches: [
          switchRow('employee_portal_enabled', 'Employee app', appOn, false),
          switchRow('subdomain_enabled', 'Company web address', false, false),
          ...(appOn ? [switchRow('employee_portal.features.tax_forms', 'Tax forms', true, true)] : []),
          switchRow('employee_portal.features.w4_requests', 'Self-service Form W-4', false, true, ['w4_digital']),
        ],
        stays_off: [],
        readiness: {
          checked_at: '2026-12-12T01:00:00Z', checks: [passed('company')],
          counsel_checks: { terms: passed('terms'), consent: passed('consent') },
          w4_checks: [{ key: 'w4_digital', name: 'Digital W-4', status: 'failed', detail: 'Turn on Digital W-4 for this company in Modules.' }],
          switch_checks: {},
          observed: { reported: true, fresh: true, verified: true, observed_at: '2026-12-12T00:59:00Z', revision: 'abc', rls_guard_mode: 'raise',
            rls_runtime_role_verified: true, rls_kill_switch_bypass: false, dependencies_healthy: true, answered_health_check: true, health_check_configured: true },
          database: { phase: 'enforced', enforced: true, kill_switch_bypass: false, enforced_tables: 120, protected_tables: 120 },
          early_access: null,
        },
        early_access: { name: 'Demo early access', can_set: false, max_days: 30, max_companies: 2, demo_companies: [], windows: [] },
      } };
    }
    await route.fulfill({ json: body });
  });
}

for (const width of [390, 1280]) {
  test(`How this client runs shows a save in view and the real web address state at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page);
    await page.goto(`/companies/${companyId}/operating-profile`);

    await openPart(page, 'Employee app');
    const webAddress = page.getByRole('link', { name: 'Change on Turn employee app on or off' });
    await expect(webAddress).toBeVisible();
    await expect(webAddress.locator('..')).toContainText('On ·');
    await expect(webAddress).toHaveAttribute('href', `/companies/${companyId}/employee-app/switch`);

    await openPart(page, 'Payroll files you import', { edit: true });
    await page.getByRole('combobox', { name: 'Tips default' }).selectOption('already_paid_out');
    await page.getByLabel('Starts on').selectOption('2026-12-06');
    await page.getByLabel('Reason for change').fill('Tips are paid out each night');
    await page.getByRole('button', { name: 'Save changes' }).click();

    const saved = page.getByText('Saved. Starts Dec 6, 2026.');
    await expect(saved).toBeInViewport();
    await expect(saved.locator('xpath=ancestor::div[@tabindex="-1"]')).toBeFocused();
    // With nothing left to save, no draft-period note sits next to Save looking like an error.
    await expect(page.getByText(/No draft pay periods/)).toHaveCount(0);
    await expect(page.getByText(/need a draft pay period/)).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  });

  test(`the switch page calls a W-4 check not needed while self-service W-4 is off at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page);
    await page.goto(`/companies/${companyId}/employee-app/switch`);

    await expect(page.getByRole('heading', { name: 'Ready to turn on' })).toBeVisible();
    await page.getByText('Everything Payroll checks').click();
    const w4 = page.getByRole('listitem').filter({ has: page.getByText('Digital W-4', { exact: true }) });
    await expect(w4.getByText('Not needed', { exact: true })).toBeVisible();
    await expect(w4.getByText('Not needed while Self-service Form W-4 is off.')).toBeVisible();
    await expect(page.getByText('Not ready', { exact: true })).toHaveCount(0);
    await expect(page.getByText('Cornerstone fixes this')).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
  });

  test(`the self-service W-4 switch reads "Not needed for this client", not an error, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockApi(page, true);
    await page.goto(`/companies/${companyId}/employee-app/switch`);

    const row = page.getByRole('listitem').filter({ has: page.getByText('Self-service Form W-4', { exact: true }) });
    const note = row.getByText("Not needed for this client. To use it later, turn on Digital W-4 in Modules first. It's off now.");
    await expect(note).toBeVisible();
    await expect(page.getByText(/Can't turn on yet/)).toHaveCount(0);
    await expect(row.getByRole('button', { name: 'Turn on' })).toBeDisabled();
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
    if (screenshotDir) {
      await note.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${screenshotDir}/${width}-w4-switch-row.png` });
    }
  });
}
