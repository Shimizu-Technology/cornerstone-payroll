import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type {
  CertifiedPayrollProjectRecord,
  CertifiedReportRecord,
  CertifiedReportsResponse,
  PortalMappingRecord,
  PortalMappingsResponse,
} from '../src/services/certified-payroll';

// CP-2.2: portal export settings on the project page and the Export action on
// the reports page, on a demo company with payroll.certified_payroll.portal_exports
// on (dark for everyone else). Phone (390px) and desktop (1280px), every API
// call mocked with made-up people and codes.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/cp-2-2-exports/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/cp-2-2-exports';
const CSV_NAME = 'Certified_PROJ-A_Payroll_1_week_ending_2026-06-13_custom_csv_v1_DRAFT.csv';

const company = {
  id: 1, name: 'Sample Builders Demo', active: true, demo: true, test_workspace: false, pay_frequency: 'weekly', active_employees: 1,
  total_employees: 1, payroll_environment: 'live', workspace_can_write: true,
  client_capabilities: ['manage_client_configuration', 'payroll_operations'],
};

const zero = '0.0000';
const totals = { workers: 1, rows: 1, st_hours: '32.0000', ot_hours: zero, fringe_credit_total: '0.00', cash_in_lieu_total: '40.00', project_gross: '599.36' };
const days = ['2026-06-07', '2026-06-08', '2026-06-09', '2026-06-10', '2026-06-11', '2026-06-12', '2026-06-13'];

const report: CertifiedReportRecord = {
  id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
  supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
  status: 'draft', wd_references: [{ regime_key: 'federal_dbra', wd_number: 'GU20260010', modification_number: '1' }], totals,
  version: '2026-06-20T00:00:00.000000Z', late_after_report_id: null, late_note: null, snapshot_sha256: 'a'.repeat(64),
  built_at: '2026-06-20T00:00:00Z', built_by_name: 'Sample Admin', ready_at: null, ready_by_name: null, stale: false,
  pdf_format: 'wh347_2025_01', export_unavailable_reason: null,
  snapshot: {
    days, totals,
    rows: [{ entry_number: 1, employee_id: 9, worker_name: 'Joaquin Cruz', classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
      apprentice: false, apprentice_level: null, daily: days.map((date, index) => ({ date, st_hours: index >= 1 && index <= 4 ? '8.0000' : zero, ot_hours: zero })),
      st_hours: '32.0000', ot_hours: zero, basic_rate: '17.4800', basic_rate_display: '17.48', ot_rate: null, ot_rate_display: null,
      cash_in_lieu_total: '40.00', fringe_credit_total: '0.00', project_gross: '599.36', wd_references: [] }],
    workers: [{ employee_id: 9, worker_name: 'Joaquin Cruz', worker_identifier: 'XXX-XX-4821',
      all_work: { paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19' }],
        gross: '599.36', net: '549.77', other_net_additions: '0.00',
        deductions: { withholding_tax: '3.74', social_security_tax: '37.16', medicare_tax: '8.69', other: [], total: '49.59' } } }],
  },
};

function listing(on: boolean): CertifiedReportsResponse {
  return {
    can_manage: true,
    projects: [{ id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true }],
    project: { id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true, next_payroll_sequence_number: 2, starts_on: '2026-06-07' },
    weeks: [{ week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false,
      held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'reported', message: null, report_id: 31, report_label: '#1' }],
    reports: [{ ...report, snapshot: undefined }],
    portal_exports: on
      ? { on: true, mappings: [{ portal_type: 'custom_csv', label: 'Custom CSV', available: true, max_rows_per_file: 200, include_pii: false }] }
      : { on: false, mappings: [] },
  };
}

const project: CertifiedPayrollProjectRecord = {
  id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', timekeeping_site_id: null, timekeeping_site_name: null,
  contractor_role: 'subcontractor', contract_number: 'W9128A-26-C-0001', subcontract_number: 'SUB-0042', prime_contractor_name: 'Sample Prime Contractors',
  contracting_agency_name: 'Sample Agency', project_location: 'Sample Village, Guam', cwhssa_applicable: true,
  weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate', ccpwr_offsets_fringe: false,
  submission_channel: 'custom_csv', requires_no_work_reports: true, starts_on: '2026-06-07', subcontract_completed_on: null,
  prime_contract_completed_on: null, next_payroll_sequence_number: 2, archived_at: null, regimes: [],
};

const mapping: PortalMappingRecord = {
  id: 3, project_id: 5, portal_type: 'custom_csv', portal_label: 'Custom CSV', format_key: 'custom_csv_v1', portal_project_code: 'PRJ-100',
  portal_contractor_id: 'SUB-7', max_rows_per_file: 200,
  classification_mappings: { 11: { portal_craft: 'CARP-01', portal_classification: 'Carpenter' }, 12: { portal_craft: 'LAB-01' } },
  deduction_mappings: { 'Union dues': 'UD' }, include_pii: false, pii_opted_in_at: null, pii_opted_in_by_name: null, lock_version: 2,
  updated_at: '2026-06-20T00:00:00Z',
};

const mappings: PortalMappingsResponse = {
  can_manage: true, can_include_pii: true,
  options: {
    portals: [
      { portal_type: 'custom_csv', label: 'Custom CSV', available: true, format_key: 'custom_csv_v1', pii_opt_in: true, unavailable_reason: null },
      { portal_type: 'lcptracker', label: 'LCPtracker', available: false, format_key: null, pii_opt_in: false,
        unavailable_reason: "LCPtracker export isn't available yet. It arrives once a sample upload file from the prime contractor confirms its exact columns. Use Custom CSV for now." },
      { portal_type: 'emars', label: 'eMars', available: false, format_key: null, pii_opt_in: false,
        unavailable_reason: "eMars export isn't available yet. It arrives once a sample upload file from the prime contractor confirms its exact columns. Use Custom CSV for now." },
    ],
    classifications: [
      { id: 11, code: 'CARP', name: 'Carpenter (Form Work Only)', status: 'active' },
      { id: 12, code: 'LAB', name: 'Laborer: Common or General', status: 'active' },
    ],
    deduction_labels: ['Other deductions', 'Retirement', 'Roth retirement', 'Union dues'],
    default_max_rows_per_file: 200, max_rows_per_file_limit: 10000,
  },
  mappings: [mapping],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

async function mockScreens(page: Page, on: boolean): Promise<string[]> {
  const exports: string[] = [];
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/reports\/31\/export(\?.*)?$/, (route) => {
    exports.push(route.request().url());
    return route.fulfill({
      status: 200, body: 'Format,Portal Project Code\r\ncustom_csv_v1,PRJ-100\r\n', contentType: 'text/csv; charset=utf-8',
      headers: { 'Content-Disposition': `attachment; filename="${CSV_NAME}"`, 'Access-Control-Expose-Headers': 'Content-Disposition' },
    });
  });
  await page.route('**/api/v1/admin/certified_payroll/reports/31', (route) => route.fulfill({ json: { can_manage: true, report } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/reports(\?.*)?$/, (route) => route.fulfill({ json: listing(on) }));
  await page.route('**/api/v1/admin/certified_payroll/projects/5/portal_mappings', (route) => route.fulfill({ json: mappings }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/projects\/5\/wage_determinations(\?.*)?$/, (route) => route.fulfill({ json: {
    can_manage: true, wage_determinations: [], classifications: [],
  } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/projects\/5(\?.*)?$/, (route) => route.fulfill({ json: {
    can_manage: true, project, portal_exports_on: on,
    options: { regimes: [], sites: [], work_categories: [],
      defaults: { weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate', ccpwr_offsets_fringe: false } },
  } }));
  return exports;
}

for (const viewport of VIEWPORTS) {
  test.describe(`CP-2.2 portal exports at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('shows the export settings on the project and edits the code maps', async ({ page }) => {
      await mockScreens(page, true);
      await page.goto('/companies/1/certified-payroll/projects/5');
      const card = page.getByRole('heading', { name: 'Portal export' });
      await expect(card).toBeVisible();
      await expect(page.getByText('Personal details left out')).toBeVisible();
      await expect(page.getByText(/LCPtracker:/)).toBeVisible();
      await expectNoSidewaysScroll(page);
      await card.evaluate((node) => node.scrollIntoView({ block: 'start' }));
      await capture(page, '01-project-export-settings', viewport.width);

      await page.getByRole('button', { name: 'Edit export settings' }).click();
      await expect(page.getByLabel('Portal craft for CARP')).toHaveValue('CARP-01');
      await page.getByRole('checkbox', { name: /Include each worker’s full SSN/ }).check();
      await expect(page.getByText('Privacy notice')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await capture(page, '02-edit-settings-privacy-notice', viewport.width);
    });

    test('exports the open report as a Custom CSV from the reports page', async ({ page }) => {
      const exports = await mockScreens(page, true);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      const button = page.getByRole('button', { name: 'Export for portal (Custom CSV)' });
      await expect(button).toBeVisible();
      await expectNoSidewaysScroll(page);
      await button.evaluate((node) => node.scrollIntoView({ block: 'center' }));
      await capture(page, '03-report-export-action', viewport.width);

      const download = page.waitForEvent('download');
      await button.click();
      expect((await download).suggestedFilename()).toBe(CSV_NAME);
      expect(exports).toHaveLength(1);
      expect(exports[0]).toContain('portal_type=custom_csv');
    });

    test('shows no export action or settings while portal exports are off', async ({ page }) => {
      await mockScreens(page, false);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      await expect(page.getByRole('button', { name: 'Download WH-347 (PDF)' })).toBeVisible();
      await expect(page.getByRole('button', { name: /Export for portal/ })).toHaveCount(0);

      await page.goto('/companies/1/certified-payroll/projects/5');
      await expect(page.getByRole('heading', { name: 'Wage regimes' })).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Portal export' })).toHaveCount(0);
    });
  });
}
