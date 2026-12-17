import { expect, test, type Page } from '@playwright/test';

// Phone sign-in can start today with no draft pay period open. Adding a pay
// setting to the same save puts the draft pay period rule back.
// Set E2E_SCREENSHOT_DIR to save shots.
const screenshotDir = process.env.E2E_SCREENSHOT_DIR;
const companyId = 3;
const today = '2026-12-12';
const phoneKey = 'employee_portal.phone_sign_in';
const phoneLabel = 'Employees can sign in with a phone number';
const entry = { storage: 'option', what: 'What it does.', example: 'Example.', effect: 'Effect.', requires: [] };
const catalog = [
  { ...entry, id: 'tips.default', label: 'Tips default', section: 'intake', type: 'enum', default: 'paid_in_check', allowed: ['paid_in_check', 'already_paid_out'] },
  { ...entry, id: phoneKey, label: phoneLabel, section: 'employee_portal', type: 'boolean', default: false, allowed: [true, false] },
];
const version = (number: number, effectiveOn: string, phone: boolean) => ({
  id: number, version: number, effective_on: effectiveOn, ends_on: null, persisted: true, reason: null, offering: 'payroll_service',
  hours_source: 'manual', intake_adapter: null, client_portal_enabled: true, employee_portal_enabled: true,
  options: { tips: { default: 'paid_in_check' }, employee_portal: { phone_sign_in: phone } },
});
const profile = (current: ReturnType<typeof version>) => ({
  client_name: 'Starfruit Lane Kitchen', as_of: today, lock_version: current.version, effective: current, history: [current],
  catalog, editable_keys: ['tips.default', phoneKey], locked_keys: [], today_forward_keys: [phoneKey],
  available_effective_dates: [], offering_presets: {}, connected_source_active: false,
});

async function mockApi(page: Page) {
  const saves: unknown[] = [];
  let current = version(1, '2026-11-22', false);
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) {
      body = { user: {
        id: 2, email: 'staff@example.test', name: 'Example Administrator', role: 'org_admin', organization_id: 1, company_id: companyId,
        capabilities: ['payroll_operations', 'manage_organization'],
        company_capabilities: { [companyId]: ['manage_client_configuration', 'manage_client_administration'] },
      } };
    } else if (path.endsWith('/companies')) {
      body = { companies: [{ id: companyId, name: 'Starfruit Lane Kitchen', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
        current_company_id: companyId, can_switch_company: false };
    } else if (path.endsWith('/operating_profile')) {
      if (request.method() === 'PATCH') {
        saves.push(request.postDataJSON());
        current = version(2, today, true);
        body = { ...profile(current), saved: current };
      } else {
        body = profile(current);
      }
    } else if (path.endsWith('/module_switches')) {
      body = { guam_today: today, practice_copy: false, modules: [] };
    }
    await route.fulfill({ json: body });
  });
  return saves;
}

for (const width of [390, 1280]) {
  test(`phone sign-in starts today on its own, but not with a pay setting, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const saves = await mockApi(page);
    await page.goto(`/companies/${companyId}/operating-profile`);

    // Booleans may be a switch or a select; the label is the contract.
    const phone = page.getByLabel(phoneLabel, { exact: true });
    await expect(phone).toBeVisible();
    if (await phone.evaluate((element) => element.tagName === 'SELECT')) await phone.selectOption('true');
    else await phone.click();

    const date = page.getByLabel('Effective date');
    const help = page.getByText('These settings don’t affect pay, so they can start today.');
    const save = page.getByRole('button', { name: 'Save operating profile' });
    await expect(date).toHaveValue(today);
    await expect(help).toBeVisible();
    await page.getByLabel('Reason for change').fill('Restaurant staff have no email');
    await expect(save).toBeEnabled();
    expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
    if (screenshotDir) {
      await save.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${screenshotDir}/${width}-starts-today.png` });
    }

    const tips = page.getByRole('combobox', { name: 'Tips default' });
    await tips.selectOption('already_paid_out');
    const mixed = page.getByText(/can start today if you save them on their own\. These changes need a draft pay period/);
    await expect(mixed).toBeVisible();
    await expect(date).toHaveValue('');
    await expect(save).toBeDisabled();
    if (screenshotDir) {
      await save.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${screenshotDir}/${width}-mixed-save.png` });
    }

    await tips.selectOption('paid_in_check');
    await expect(date).toHaveValue(today);
    await save.click();
    await expect(page.getByText('Version 2 saved, effective Dec 12, 2026.')).toBeInViewport();
    expect(saves).toEqual([expect.objectContaining({ effective_on: today, lock_version: 1, changes: { [phoneKey]: true } })]);
  });
}
