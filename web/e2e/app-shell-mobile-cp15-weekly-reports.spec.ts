import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type { CertifiedReportRecord, CertifiedReportRow, CertifiedReportsResponse } from '../src/services/certified-payroll';

// CP-1.5: weekly certified reports (numbering, No Work, Final, snapshot) on a
// demo company (the module is dark for real companies). Phone (390px) and
// desktop (1280px), every API call mocked with made-up people.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/cp15-weekly-reports/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/cp15-weekly-reports';

const company = {
  id: 1, name: 'Sample Builders Demo', active: true, demo: true, test_workspace: false, pay_frequency: 'weekly', active_employees: 3,
  total_employees: 3, payroll_environment: 'live', workspace_can_write: true,
  client_capabilities: ['manage_client_configuration', 'payroll_operations'],
};

const days = ['2026-06-07', '2026-06-08', '2026-06-09', '2026-06-10', '2026-06-11', '2026-06-12', '2026-06-13'];
const zero = '0.0000';
const wd = { regime_key: 'federal_dbra' as const, wd_number: 'GU20260010', modification_number: '1' };
const totals = { workers: 2, rows: 3, st_hours: '76.0000', ot_hours: '4.0000', fringe_credit_total: '0.00', cash_in_lieu_total: '20.00', project_gross: '1403.76' };
const hours = (pattern: number[], ot: number[] = []): CertifiedReportRow['daily'] => days.map((date, index) => ({
  date, st_hours: `${pattern[index] ?? 0}.0000`, ot_hours: `${ot[index] ?? 0}.0000`,
}));

const report1: CertifiedReportRecord = {
  id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
  supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
  status: 'draft', wd_references: [wd], totals, version: '2026-06-20T00:00:00.000000Z', late_after_report_id: null, late_note: null, snapshot_sha256: 'a'.repeat(64), built_at: '2026-06-20T00:00:00Z',
  built_by_name: 'Sample Admin', ready_at: null, ready_by_name: null, stale: false,
  snapshot: {
    days, totals,
    rows: [
      { entry_number: 1, employee_id: 9, worker_name: 'Joaquin Cruz', classification_code: 'LAB', classification_name: 'Laborer: Common or General',
        apprentice: false, apprentice_level: null, daily: hours([0, 8, 8, 4]), st_hours: '20.0000', ot_hours: zero,
        basic_rate: '15.0000', basic_rate_display: '15.00', ot_rate: null, ot_rate_display: null,
        cash_in_lieu_total: '0.00', fringe_credit_total: '0.00', project_gross: '300.00', wd_references: [wd] },
      { entry_number: 2, employee_id: 9, worker_name: 'Joaquin Cruz', classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
        apprentice: false, apprentice_level: null, daily: hours([0, 0, 0, 4, 8, 4]), st_hours: '16.0000', ot_hours: zero,
        basic_rate: '17.4800', basic_rate_display: '17.48', ot_rate: null, ot_rate_display: null,
        cash_in_lieu_total: '20.00', fringe_credit_total: '0.00', project_gross: '299.68', wd_references: [wd] },
      { entry_number: 3, employee_id: 12, worker_name: 'Alexandrina Featherstonehaugh-Montgomery', classification_code: 'CARP',
        classification_name: 'Carpenter (Form Work Only)', apprentice: false, apprentice_level: null,
        daily: hours([0, 8, 8, 8, 8, 8], [0, 0, 0, 0, 0, 4]), st_hours: '40.0000', ot_hours: '4.0000',
        basic_rate: '17.4800', basic_rate_display: '17.48', ot_rate: '26.2200', ot_rate_display: '26.22',
        cash_in_lieu_total: '0.00', fringe_credit_total: '0.00', project_gross: '804.08', wd_references: [wd] },
    ],
    workers: [
      { employee_id: 9, worker_name: 'Joaquin Cruz', worker_identifier: 'XXX-XX-6789',
        all_work: { paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19' }],
          gross: '797.27', net: '700.00', other_net_additions: '0.00',
          deductions: { withholding_tax: '40.00', social_security_tax: '49.43', medicare_tax: '7.84', other: [], total: '97.27' } } },
      { employee_id: 12, worker_name: 'Alexandrina Featherstonehaugh-Montgomery', worker_identifier: 'Employee 12',
        // A two-week paycheck: shown in full, with a note that it also appears on the other week's report.
        all_work: { paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-20', pay_date: '2026-06-26' }],
          gross: '804.08', net: '690.41', other_net_additions: '0.00',
          deductions: { withholding_tax: '38.15', social_security_tax: '49.85', medicare_tax: '11.66',
            other: [{ label: 'Medical premium', amount: '14.01' }], total: '113.67' } } },
    ],
  },
};

const report2: CertifiedReportRecord = {
  ...report1, id: 32, label: '#2', payroll_sequence_number: 2, week_starting_on: '2026-06-14', week_ending_on: '2026-06-20',
  no_work_performed: true, final_report: false, status: 'ready_for_signature', totals: null, snapshot: undefined,
  ready_at: '2026-06-22T00:00:00Z', ready_by_name: 'Sample Admin',
};

const listing: CertifiedReportsResponse = {
  can_manage: true,
  projects: [
    { id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true },
    { id: 6, code: 'PROJ-B', name: 'Dededo School Annex', status: 'active', requires_no_work_reports: false },
  ],
  project: {
    id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true,
    next_payroll_sequence_number: 3, starts_on: '2026-06-07',
  },
  weeks: [
    { week_starting_on: '2026-06-28', week_ending_on: '2026-07-04', first_day: '2026-06-28', last_day: '2026-07-04', partial: false, held_ranges: [{ start: '2026-06-28', end: '2026-07-04' }], state: 'waiting', message: 'Commit the June 28, 2026 to July 4, 2026 payroll first.', report_id: null, report_label: null },
    { week_starting_on: '2026-06-21', week_ending_on: '2026-06-27', first_day: '2026-06-21', last_day: '2026-06-27', partial: false, held_ranges: [{ start: '2026-06-21', end: '2026-06-27' }], state: 'ready', message: null, report_id: null, report_label: null },
    { week_starting_on: '2026-06-14', week_ending_on: '2026-06-20', first_day: '2026-06-14', last_day: '2026-06-20', partial: false, held_ranges: [{ start: '2026-06-14', end: '2026-06-20' }], state: 'reported', message: null, report_id: 32, report_label: '#2' },
    { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false, held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'reported', message: null, report_id: 31, report_label: '#1' },
  ],
  reports: [{ ...report2 }, { ...report1, snapshot: undefined }],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

async function mockScreen(page: Page): Promise<string[]> {
  const builds: string[] = [];
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  } }));
  await page.route('**/api/v1/admin/certified_payroll/reports/31', (route) => route.fulfill({ json: { can_manage: true, report: { ...report1, later_report_label: '#2' } } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/reports(\?.*)?$/, (route) => {
    if (route.request().method() === 'POST') {
      builds.push(String((route.request().postDataJSON() as { week_starting_on: string }).week_starting_on));
      return route.fulfill({ json: { report: { ...report1, id: 33, label: '#3', payroll_sequence_number: 3, week_starting_on: '2026-06-21', week_ending_on: '2026-06-27' } } });
    }
    return route.fulfill({ json: listing });
  });
  return builds;
}

for (const viewport of VIEWPORTS) {
  test.describe(`CP-1.5 weekly reports at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('lists weeks in order, builds the next number and shows a frozen report', async ({ page }) => {
      const builds = await mockScreen(page);
      await page.goto('/companies/1/certified-payroll/reports');
      await expect(page.getByText('Weeks to report')).toBeVisible();
      await expect(page.getByRole('button', { name: /Report #2 · week of/ })).toBeVisible();
      const build = page.getByRole('button', { name: 'Build report #3' });
      await expect(build).toBeVisible();
      await expectNoSidewaysScroll(page);
      await capture(page, '01-weeks-and-reports', viewport.width);

      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      await expect(page.getByText('All work (the whole paycheck)')).toBeVisible();
      await expect(page.getByText('Joaquin Cruz · XXX-XX-6789')).toBeVisible();
      await expect(page.getByText(/it also appears on the other week\(s\) it covers/)).toBeVisible();
      await expect(page.getByRole('button', { name: 'Mark as Final report' })).toBeDisabled();
      await expect(page.getByText(/Report #2 covers a later week/)).toBeVisible();
      if (viewport.width < 1024) {
        // Phones show each day's hours in the row card.
        await expect(page.getByLabel('Daily hours for Alexandrina Featherstonehaugh-Montgomery, Carpenter (Form Work Only)')).toBeVisible();
      }
      await expectNoSidewaysScroll(page);
      // The desktop shell scrolls an inner pane, so bring the frozen rows into the shot.
      if (viewport.width >= 1024) {
        await page.getByText('All work (the whole paycheck)').evaluate((node) => node.scrollIntoView({ block: 'center' }));
      }
      await capture(page, '02-report-detail', viewport.width);

      await build.click();
      await expect.poll(() => builds).toEqual(['2026-06-21']);
    });
  });
}
