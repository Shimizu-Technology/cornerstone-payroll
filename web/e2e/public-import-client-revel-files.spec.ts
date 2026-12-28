import { expect, test } from '@playwright/test';

// Import Revel hours when the client already sent files for the payday, against
// made-up records. IMPORT_SCREENSHOTS=<folder> also saves a picture;
// CAPTURE_BEFORE=1 only takes it, for main's screens.
const screenshotDir = process.env.IMPORT_SCREENSHOTS;
const before = process.env.CAPTURE_BEFORE === '1';

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 800 }]) {
  test(`Import Revel hours offers the client's files first, at ${size.width}px`, async ({ page }) => {
    await page.setViewportSize(size);
    const company = { id: 7, name: 'Harbor Finch Demo', organization_id: 4, organization_name: 'Tasa Bookkeeping',
      active: true, payroll_environment: 'live', workspace_can_write: true, workspace_write_permissions: null, demo: true };
    const descriptor = { key: 'mosa_revel', label: 'Revel hours + workbook', source_label: 'Revel Payroll', parser_version: 'mosa_revel:v1',
      extraction: 'deterministic', accepts_pasted_text: false, tracks_reviewed_hours: true, employee_match: 'name_fuzzy',
      idempotency: 'files_period_roster_loans_and_workweek', reports_overtime: true, tips_default: 'paid_in_check', overtime_mode: 'source_reports',
      workweek_alignment: 'warn_if_offset', required_sources: ['revel_hours'], files: [], portal: { submittable: true, role_map: {} } };
    await page.route('**/api/v1/**', route => {
      const path = new URL(route.request().url()).pathname;
      if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
        id: 1, role: 'admin', name: 'Demo Accountant', organization_id: 4, organization_name: 'Tasa Bookkeeping', company_id: 7,
        assigned_company_ids: [7], capabilities: ['payroll_operations', 'staff_workspace'],
      } } });
      if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [company], current_company_id: 7 } });
      if (path.endsWith('/admin/pay_periods/8')) return route.fulfill({ json: { pay_period: {
        id: 8, company_id: 7, status: 'draft', cycle: 'regular', run_purpose: 'regular', start_date: '2026-12-14', end_date: '2026-12-27',
        pay_date: '2026-12-31', payroll_items: [], payroll_intake_source_types: ['mosa_revel'], payroll_intake_adapters: [descriptor],
        time_tracking: { active_source_types: [], linked_aire_records: [] },
        client_files: { period_id: 9, submission_id: 22, revision: 1, submitted_at: '2026-12-28T00:10:00Z', status: 'waiting', blocks_calculation: false },
      } } });
      if (path.endsWith('/admin/employees')) return route.fulfill({ json: { data: [], meta: { total_pages: 1 } } });
      return route.fulfill({ status: 404, json: { error: 'Unused fixture endpoint' } });
    });

    await page.goto('/companies/7/pay-runs/8/work');
    await page.getByLabel('More payroll actions').filter({ visible: true }).click();
    await page.getByRole('button', { name: 'Import Revel hours' }).filter({ visible: true }).click();
    await expect(page.getByRole('dialog').first()).toBeVisible();
    if (!before) {
      const chooser = page.getByRole('dialog', { name: 'Import Revel hours' });
      await expect(chooser.getByRole('button', { name: 'Use the client’s files' })).toBeVisible();
      await expect(chooser.getByRole('button', { name: 'Choose another file' })).toBeVisible();
      expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(1);
    }
    if (screenshotDir) {
      await page.waitForTimeout(400);
      await page.screenshot({ path: `${screenshotDir}/import-revel-hours-${size.width}.png`, animations: 'disabled' });
    }
  });
}
