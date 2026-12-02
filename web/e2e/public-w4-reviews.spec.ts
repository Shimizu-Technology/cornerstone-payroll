import { expect, test } from '@playwright/test';

const payDate = '2026-07-17';
const target = {
  pay_date: payDate, effective_on: '2026-07-04', all_open_drafts: false, recalculation_needed: true,
  needs_confirmation: false, current_election_id: 3, late: false,
  changes: [{ label: 'Filing status', before: 'Single', after: 'Married' }],
  withholding_preview: { before: 125, after: 75, gross: 2000 },
  runs: [{
    id: 4, pay_date: payDate, start_date: '2026-06-29', end_date: '2026-07-12',
    status: 'calculated', run_purpose: 'regular', predicted: false,
  }],
};

for (const width of [390, 1280]) {
  test(`staff apply and invalidate a W-4 at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const requests = [
      { id: 41, employee_name: 'Taylor Synthetic', status: 'pending' },
      { id: 42, employee_name: 'Morgan Synthetic', status: 'pending' },
    ];
    const summary = (row: typeof requests[number]) => ({
      ...row, employee_id: row.id, company_name: 'Harbor Synthetic Co',
      received_on: '2026-06-12', due_on: '2026-07-12', apply_by: target, attention: true,
      signing_mode: 'paper', changes: target.changes, flags: [],
    });
    await page.route('**/api/v1/**', async (route) => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      if (path.endsWith('/auth/me')) {
        return route.fulfill({ json: { user: {
          id: 2, name: 'Example Admin', email: 'admin@example.test', role: 'org_admin', organization_id: 1,
          company_id: 1, capabilities: ['payroll_operations', 'manage_client_configuration'],
          company_capabilities: { 1: ['payroll_operations', 'manage_client_configuration'] },
        } } });
      }
      if (path.endsWith('/companies')) {
        return route.fulfill({ json: {
          companies: [{ id: 1, name: 'Harbor Synthetic Co', active: true, w4_digital_enabled: true }],
          current_company_id: 1, can_switch_company: false,
        } });
      }
      if (path.endsWith('/w4_reviews')) {
        return route.fulfill({ json: { data: requests.filter((row) => row.status === 'pending').map(summary) } });
      }
      const reviewMatch = path.match(/\/w4_reviews\/(\d+)(?:\/(apply|invalid))?$/);
      const row = requests.find((item) => item.id === Number(reviewMatch?.[1]));
      if (row && reviewMatch) {
        if (reviewMatch[2] === 'apply') {
          expect(request.postDataJSON()).toMatchObject({ effective_on: '2026-07-04', target_pay_date: payDate });
          row.status = 'approved';
        } else if (reviewMatch[2] === 'invalid') {
          expect(request.postDataJSON()).toMatchObject({ reason: 'other', note: 'Synthetic form missing a signature' });
          row.status = 'rejected';
        }
        return route.fulfill({ json: { data: {
          ...summary(row), can_review: row.status === 'pending', can_download_agency_copy: false,
          scan_upload_ids: [], form_year: 2026, signed_on: '2026-06-10',
          timing: { default_effective_on: target.effective_on, default_pay_date: payDate, targets: [target], conflict: null },
        } } });
      }
      return route.fulfill({ json: { data: [] } });
    });

    await page.goto('/companies/1/employees/w4-reviews');
    await page.getByRole('link', { name: 'Taylor Synthetic' }).click({ timeout: 5000 });
    await expect(page.getByText('Recalculation needed', { exact: false })).toBeVisible();
    await page.getByRole('button', { name: /Apply starting/ }).click();
    await expect(page.getByText('W-4 applied', { exact: true })).toBeVisible();
    await page.getByRole('link', { name: 'Back to W-4 reviews' }).click();
    await expect(page.getByRole('link', { name: 'Taylor Synthetic' })).toHaveCount(0);
    await page.getByRole('link', { name: 'Morgan Synthetic' }).click();
    await page.getByRole('button', { name: 'Treat as invalid', exact: true }).click();
    await page.getByLabel('Reason', { exact: true }).selectOption('other');
    await expect(page.getByRole('button', { name: 'Confirm invalid' })).toBeDisabled();
    await page.getByLabel('Staff note').fill('Synthetic form missing a signature');
    await page.getByRole('button', { name: 'Confirm invalid' }).click();
    await expect(page.getByText('W-4 marked invalid', { exact: true })).toBeVisible();
    await page.getByRole('link', { name: 'Back to W-4 reviews' }).click();
    await expect(page.getByText('No W-4s are waiting for review.')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  });
}
