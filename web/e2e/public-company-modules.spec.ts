import { expect, test } from '@playwright/test';
import { openPart } from './helpers/operating-profile';
import type { CompanyModule } from '../src/services/module-switches';

const companyId = 1;
const key = 'hr.checklists';
const actor = 'Example Administrator';
const at = '2026-12-01T18:00:00Z';
const profile = {
  as_of: '2026-12-02', client_name: 'Example Client', lock_version: 0,
  available_effective_dates: [], effective: { effective_on: '2026-12-02', options: {}, persisted: false },
  history: [], catalog: [], editable_keys: [], locked_keys: [], offering_presets: {}, connected_source_active: false,
};

for (const { width, role } of [
  { width: 390, role: 'org_admin' },
  { width: 1440, role: 'org_admin' },
  { width: 1440, role: 'accountant' },
]) {
  const canManage = role === 'org_admin';
  test(`${role} ${canManage ? 'toggles' : 'views'} a client module at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 850 });
    let module: CompanyModule = {
      key, label: 'Staff checklists', on: false, latest_id: null, parent_label: null, parent_on: true,
      required_checks: {}, activation_blocker: null, missed_notifications: 0, history: [],
    };
    await page.route('**/api/v1/**', async route => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
      if (path.endsWith('/auth/me')) {
        body = { user: {
          id: 2, email: 'staff@example.test', name: actor, role, organization_id: 1, company_id: companyId,
          capabilities: ['payroll_operations', ...(canManage ? ['manage_organization'] : [])],
          company_capabilities: { [companyId]: ['manage_client_configuration'] },
        } };
      } else if (path.endsWith('/companies')) {
        body = { companies: [{ id: companyId, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
          current_company_id: companyId, can_switch_company: false };
      } else if (path.endsWith('/operating_profile')) {
        expect(request.method()).toBe('GET');
        body = profile;
      } else if (path.endsWith('/module_switches')) {
        if (request.method() === 'PATCH') {
          expect(canManage).toBe(true);
          const input = request.postDataJSON();
          expect(input.key).toBe(key);
          expect(input.expected_id).toBe(module.latest_id);
          module = { ...module, on: input.on, latest_id: 10, history: [
            { id: 10, at, by: actor, on: input.on, reason: input.reason }, ...module.history,
          ] };
        }
        body = { guam_today: '2026-12-02', practice_copy: false, modules: [module] };
      }
      await route.fulfill({ json: body });
    });

    await page.goto(`/companies/${companyId}/operating-profile`);
    await openPart(page, 'Modules');
    if (!canManage) {
      await expect(page.getByRole('heading', { name: 'Staff checklists' })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Turn on Staff checklists' })).toHaveCount(0);
      return;
    }
    await page.getByRole('button', { name: 'Turn on Staff checklists' }).click();
    await expect(page.getByLabel('Catch-up from (optional)')).toHaveAttribute('min', '2026-10-03');
    await expect(page.getByLabel('Catch-up from (optional)')).toHaveAttribute('max', '2026-12-02');
    await page.getByRole('button', { name: 'Confirm turn on' }).click();
    await expect(page.getByText('Staff checklists turned on.')).toBeVisible();
    await page.getByRole('button', { name: 'Turn off Staff checklists' }).click();
    await expect(page.getByText(/at most one per person/)).toBeVisible();
    await page.getByLabel('Reason for turning off').fill('Pause rollout');
    await page.getByRole('button', { name: 'Confirm turn off' }).click();
    await expect(page.getByText('Staff checklists turned off.')).toBeVisible();

    await page.reload();
    await page.getByText('Change history', { exact: true }).click();
    await expect(page.getByText('Pause rollout')).toBeVisible();
    // A 44px tap target on a phone.
    const summary = (await page.getByText('Change history', { exact: true }).boundingBox())!;
    console.log(`Change history summary at ${width}px: ${summary.height}px tall`);
    if (width < 640) expect(summary.height).toBeGreaterThanOrEqual(44);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });
}
