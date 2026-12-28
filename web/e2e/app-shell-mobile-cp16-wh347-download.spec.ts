import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type { CertifiedReportRecord, CertifiedReportRow, CertifiedReportsResponse } from '../src/services/certified-payroll';

// CP-1.6: downloading a weekly certified report on Form WH-347 from the
// reports page, on a demo company (the module is dark for real companies).
// Phone (390px) and desktop (1280px), every API call mocked with made-up people.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/cp16-wh347-download/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/cp16-wh347-download';
const FILENAME = 'WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_DRAFT.pdf';

const company = {
  id: 1, name: 'Sample Builders Demo', active: true, demo: true, test_workspace: false, pay_frequency: 'weekly', active_employees: 1,
  total_employees: 1, payroll_environment: 'live', workspace_can_write: true,
  client_capabilities: ['manage_client_configuration', 'payroll_operations'],
};

const days = ['2026-06-07', '2026-06-08', '2026-06-09', '2026-06-10', '2026-06-11', '2026-06-12', '2026-06-13'];
const zero = '0.0000';
const wd = { regime_key: 'federal_dbra' as const, wd_number: 'GU20260010', modification_number: '1' };
const totals = { workers: 1, rows: 1, st_hours: '32.0000', ot_hours: zero, fringe_credit_total: '0.00', cash_in_lieu_total: '40.00', project_gross: '599.36' };
const daily: CertifiedReportRow['daily'] = days.map((date, index) => ({ date, st_hours: index >= 1 && index <= 4 ? '8.0000' : zero, ot_hours: zero }));

const report: CertifiedReportRecord = {
  id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
  supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
  status: 'draft', wd_references: [wd], totals, version: '2026-06-20T00:00:00.000000Z', late_after_report_id: null, late_note: null,
  snapshot_sha256: 'a'.repeat(64), built_at: '2026-06-20T00:00:00Z', built_by_name: 'Sample Admin', ready_at: null, ready_by_name: null,
  stale: false, pdf_format: 'wh347_2025_01',
  snapshot: {
    days, totals,
    rows: [{ entry_number: 1, employee_id: 9, worker_name: 'Joaquin Cruz', classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
      apprentice: false, apprentice_level: null, daily, st_hours: '32.0000', ot_hours: zero, basic_rate: '17.4800', basic_rate_display: '17.48',
      ot_rate: null, ot_rate_display: null, cash_in_lieu_total: '40.00', fringe_credit_total: '0.00', project_gross: '599.36', wd_references: [wd] }],
    workers: [{ employee_id: 9, worker_name: 'Joaquin Cruz', worker_identifier: 'XXX-XX-4821',
      all_work: { paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19' }],
        gross: '599.36', net: '549.77', other_net_additions: '0.00',
        deductions: { withholding_tax: '3.74', social_security_tax: '37.16', medicare_tax: '8.69', other: [], total: '49.59' } } }],
  },
};

const listing: CertifiedReportsResponse = {
  can_manage: true,
  projects: [{ id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true }],
  project: { id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true, next_payroll_sequence_number: 2, starts_on: '2026-06-07' },
  weeks: [
    { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false,
      held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'reported', message: null, report_id: 31, report_label: '#1' },
  ],
  reports: [{ ...report, snapshot: undefined }],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

async function mockScreen(page: Page): Promise<string[]> {
  const downloads: string[] = [];
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  } }));
  await page.route('**/api/v1/admin/certified_payroll/reports/31/pdf', (route) => {
    downloads.push(route.request().url());
    return route.fulfill({
      status: 200, body: Buffer.from('%PDF-1.6\n% sample\n'), contentType: 'application/pdf',
      headers: { 'Content-Disposition': `attachment; filename="${FILENAME}"`, 'Access-Control-Expose-Headers': 'Content-Disposition' },
    });
  });
  await page.route('**/api/v1/admin/certified_payroll/reports/31', (route) => route.fulfill({ json: { can_manage: true, report } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/reports(\?.*)?$/, (route) => route.fulfill({ json: listing }));
  return downloads;
}

for (const viewport of VIEWPORTS) {
  test.describe(`CP-1.6 WH-347 download at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('downloads the open report as a DRAFT WH-347 PDF', async ({ page }) => {
      const downloads = await mockScreen(page);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      const button = page.getByRole('button', { name: 'Download WH-347 (PDF)' });
      await expect(button).toBeVisible();
      await expect(page.getByText('Every page is marked DRAFT until the report is signed.')).toBeVisible();
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow).toBeLessThanOrEqual(0);
      await button.evaluate((node) => node.scrollIntoView({ block: 'center' }));
      await capture(page, '01-download-action', viewport.width);

      const download = page.waitForEvent('download');
      await button.click();
      expect((await download).suggestedFilename()).toBe(FILENAME);
      expect(downloads).toHaveLength(1);
    });
  });
}
