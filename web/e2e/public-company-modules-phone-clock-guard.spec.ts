import { expect, test } from '@playwright/test';
import { openPart } from './helpers/operating-profile';
import type { CompanyModule } from '../src/services/module-switches';

// W-F PR 4: the Phone clock go-live blocker links to each pay run it names,
// and the switch-on form warns when a run covers today or later.
const companyId = 1;
const key = 'timekeeping.phone_clock';
const blocker = "Time tracking can't start for this company yet. It has 1 pay run to review first: regular payroll paid "
  + "Nov 13, 2026 (committed, time needs an admin's review). Clock time on its dates is already recorded, so a committed "
  + "run's checks are paused until an admin reviews the time, and an approved run must be unapproved, recalculated and "
  + 'approved again before it can be committed.';
const warning = "Time clocked on dates already covered by a committed payroll will pause that payroll's checks until an "
  + 'admin reviews it. Start on the first day of a pay period to avoid this.';
const profile = {
  as_of: '2026-12-02', client_name: 'Example Client', lock_version: 0,
  available_effective_dates: [], effective: { effective_on: '2026-12-02', options: {}, persisted: false },
  history: [], catalog: [], editable_keys: [], locked_keys: [], offering_presets: {}, connected_source_active: false,
};

function phoneClock(overrides: Partial<CompanyModule>): CompanyModule {
  return {
    key, label: 'Phone clock', on: false, latest_id: null, parent_label: null, parent_on: true,
    required_checks: { workweek_and_breaks: 'Confirmed workweek, break and meal rules with the client' },
    activation_blocker: null, activation_warnings: [], activation_blocker_runs: [], missed_notifications: 0, history: [],
    ...overrides,
  };
}

for (const width of [390, 1280]) {
  test(`Phone clock go-live blocker links each run, and the switch-on form warns, at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 850 });
    let module = phoneClock({
      activation_blocker: blocker,
      activation_blocker_runs: [{ id: 42, label: "regular payroll paid Nov 13, 2026 (committed, time needs an admin's review)" }],
    });
    await page.route('**/api/v1/**', async route => {
      const path = new URL(route.request().url()).pathname;
      let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
      if (path.endsWith('/auth/me')) {
        body = { user: {
          id: 2, email: 'staff@example.test', name: 'Example Administrator', role: 'org_admin', organization_id: 1,
          company_id: companyId, capabilities: ['payroll_operations', 'manage_organization'],
          company_capabilities: { [companyId]: ['manage_client_configuration'] },
        } };
      } else if (path.endsWith('/companies')) {
        body = { companies: [{ id: companyId, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
          current_company_id: companyId, can_switch_company: false };
      } else if (path.endsWith('/operating_profile')) {
        body = profile;
      } else if (path.endsWith('/module_switches')) {
        body = { guam_today: '2026-12-14', practice_copy: false, modules: [module] };
      }
      await route.fulfill({ json: body });
    });

    await page.goto(`/companies/${companyId}/operating-profile`);
    await openPart(page, 'Modules');
    await expect(page.getByText(blocker)).toBeVisible();
    const link = page.getByRole('link', { name: "Review regular payroll paid Nov 13, 2026 (committed, time needs an admin's review)" });
    await expect(link).toHaveAttribute('href', `/companies/${companyId}/pay-runs/42/overview`);
    await expect(page.getByRole('button', { name: 'Turn on Phone clock' })).toHaveCount(0);
    await link.scrollIntoViewIfNeeded();
    if (process.env.E2E_SCREENSHOT_DIR) {
      await page.screenshot({ path: `${process.env.E2E_SCREENSHOT_DIR}/phone-clock-blocker-${width}.png`, fullPage: true });
    }
    if (width < 640) expect((await link.boundingBox())!.height).toBeGreaterThanOrEqual(44);

    module = phoneClock({ activation_warnings: [warning] });
    await page.reload();
    await page.getByRole('button', { name: 'Turn on Phone clock' }).click();
    await expect(page.getByText(warning)).toBeVisible();
    await page.getByText(warning).scrollIntoViewIfNeeded();
    if (process.env.E2E_SCREENSHOT_DIR) {
      await page.screenshot({ path: `${process.env.E2E_SCREENSHOT_DIR}/phone-clock-warning-${width}.png`, fullPage: true });
    }
  });
}
