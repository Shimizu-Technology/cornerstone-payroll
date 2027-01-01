import { expect, test, type Page } from '@playwright/test';
import type { WorkProfileReviewRow } from '../src/services/work-profile-reviews';
import type { EmployeeWorkProfile, EmployeeWorkProfileInput } from '../src/types';

const before = process.env.BEFORE === '1';
const average = 'weighted_average_778_115';
const suggestion: EmployeeWorkProfileInput = {
  effective_on: '2026-12-27', pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {},
  timekeeping_mode: 'manual', source: 'operator_confirmed',
};
const confirmedProfile: EmployeeWorkProfile = { ...suggestion, id: 44, employee_id: 4, company_id: 1, confirmation_status: 'confirmed', mixed_rate_pay_basis: null };
const worker = {
  job_title: 'Cook', department_name: 'Kitchen', employment_type: 'hourly', salary_type: null,
  pay_rate: '20', pay_frequency: 'biweekly', hire_date: '2026-10-01', status_reason: null,
  mode: 'replace', profile_id: null, earliest_effective_on: '2026-10-01', suggested_effective_on: suggestion.effective_on,
} as const;

async function stubWorkProfiles(page: Page): Promise<void> {
  let rows: WorkProfileReviewRow[] = [
    { ...worker, employee_id: 2, name: 'Avery Sample', status: 'suggested', fixable: true, multiple_hourly_rates: true, current_profile: null, suggestion },
    { ...worker, employee_id: 3, name: 'Blake Sample', status: 'suggested', fixable: true, multiple_hourly_rates: false, current_profile: null, suggestion },
    { ...worker, employee_id: 4, name: 'Casey Sample', status: 'confirmed', fixable: false, multiple_hourly_rates: true, current_profile: confirmedProfile, suggestion: null },
  ];
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [] };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'staff@example.test', name: 'Sample Manager', role: 'manager', company_id: 1, organization_id: 1, assigned_company_ids: [1], capabilities: ['manage_client_configuration'] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, organization_id: 1, name: 'Example Kitchen', active: true, payroll_environment: 'live', client_capabilities: ['manage_client_configuration'] }], current_company_id: 1 };
    else if (path.endsWith('/employee_work_profile_reviews')) body = { data: { rows, counts: { suggested: 2, confirmed: 1 }, can_confirm: true, max_rows: 200, open_period_start: null, coverage_start: suggestion.effective_on } };
    else if (path.endsWith('/employee_work_profile_reviews/confirm')) {
      const submitted = route.request().postDataJSON().rows as Array<{ employee_id: number; work_profile: EmployeeWorkProfileInput }>;
      expect(submitted.map(({ work_profile }) => work_profile.mixed_rate_pay_basis)).toEqual([average, null]);
      const confirmed = submitted.map(({ employee_id, work_profile }) => ({
        employee_id, profile: { ...confirmedProfile, ...work_profile, id: employee_id + 40, employee_id },
      }));
      rows = rows.map((row) => {
        const saved = confirmed.find(({ employee_id }) => employee_id === row.employee_id);
        return saved ? { ...row, status: 'confirmed', fixable: false, current_profile: saved.profile, suggestion: null } : row;
      });
      body = { data: { confirmed } };
    } else if (path.endsWith('/admin/payroll_fields')) {
      body = { payroll_fields: [] };
    } else if (path.endsWith('/admin/employees/4/payroll_fields')) {
      body = { employee_payroll_fields: [] };
    } else if (path.endsWith('/admin/employees/4')) {
      body = { data: { ...worker, id: 4, company_id: 1, first_name: 'Casey', last_name: 'Sample', full_name: 'Casey Sample', status: 'active', current_work_profile: confirmedProfile } };
    } else if (path.endsWith('/admin/employees/4/work_profiles') && route.request().method() === 'POST') {
      const { work_profile } = route.request().postDataJSON();
      expect(work_profile.mixed_rate_pay_basis).toBe(average);
      body = { data: { ...confirmedProfile, ...work_profile, id: 45 } };
    }
    await route.fulfill({ json: body });
  });
}

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test(`work profiles let staff confirm the two-rate choice at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await stubWorkProfiles(page);
    await page.goto('/companies/1/employees/work-profiles');
    await page.getByRole('tab', { name: /^All/ }).click();
    await expect(page.getByText('Casey Sample')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    if (process.env.EVIDENCE_DIR) {
      await page.evaluate(() => scrollTo(0, 0));
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/${before ? 'before' : 'after'}-${viewport.width}.png`, fullPage: true, animations: 'disabled' });
    }
    if (before) return;

    await expect(page.getByText(/If they work at two pay rates in a week/)).toHaveCount(1);
    await expect(page.getByText('Multiple pay rates')).toHaveCount(2);
    await page.getByRole('button', { name: 'Setting missing (1)' }).click();
    await expect(page.getByRole('link', { name: 'Set two-rate overtime' })).toHaveAttribute('href', /\/employees\/4\/edit\?.*#employee-work-profile$/);
    if (process.env.EVIDENCE_DIR && viewport.width === 1280) {
      await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/after-1280-missing.png`, animations: 'disabled' });
    }
    await page.getByRole('tab', { name: /^Needs action/ }).click();
    const avery = page.getByRole('checkbox', { name: 'Use average for Avery Sample' });
    const blake = page.getByRole('checkbox', { name: 'Use average for Blake Sample' });
    await expect(avery).toBeChecked();
    await blake.press('Space');
    await expect(blake).not.toBeChecked();
    await expect(avery).toBeChecked();
    await page.getByRole('checkbox', { name: 'Select all shown (2)' }).click();
    const confirm = page.getByRole('button', { name: 'Confirm selected (2)' });
    await confirm.scrollIntoViewIfNeeded();
    const metrics = {
      overflow: await page.evaluate(() => document.documentElement.scrollWidth - innerWidth),
      navToggles: await page.getByRole('button', { name: /^Open navigation/ }).count(),
      actionTop: await confirm.evaluate((button) => Math.round(button.getBoundingClientRect().top)),
      viewportHeight: viewport.height,
    };
    expect(metrics.overflow).toBe(0);
    expect(metrics.navToggles).toBe(viewport.width === 390 ? 1 : 0);
    expect(metrics.actionTop).toBeGreaterThanOrEqual(0);
    expect(metrics.actionTop).toBeLessThan(metrics.viewportHeight);
    if (process.env.EVIDENCE_DIR) console.log(`${viewport.width}px ${JSON.stringify(metrics)}`);

    await confirm.press('Enter');
    await page.getByRole('button', { name: 'Confirm 2', exact: true }).press('Enter');
    await expect(page.getByText('Confirmed 2 work profiles.')).toBeVisible();

    await page.getByRole('button', { name: 'Setting missing (2)' }).click();
    await page.getByRole('listitem', { name: 'Casey Sample' }).getByRole('link', { name: 'Set two-rate overtime' }).press('Enter');
    const profile = page.locator('#employee-work-profile');
    await expect(profile).toBeFocused();
    await profile.getByRole('button', { name: 'Change profile' }).press('Enter');
    const dialog = page.getByRole('dialog');
    await expect(dialog.getByRole('checkbox', { name: /overtime uses the average/ })).toBeChecked();
    await dialog.getByRole('button', { name: 'Confirm new profile' }).press('Enter');
    await expect(profile.getByText('Two-rate overtime uses the average')).toBeVisible();
  });
}
