import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type {
  CertifiedPayrollProjectRecord,
  CertifiedPayrollProjectsResponse,
  CertifiedReportRecord,
  CertifiedReportRow,
  CertifiedReportSignature,
  CertifiedReportsResponse,
  CertifiedSigningCeremony,
  CertifyingOfficialsResponse,
} from '../src/services/certified-payroll';

// CP-1.7: signing a weekly certified report's Statement of Compliance on a
// demo company (the module is dark for real companies), and naming the
// certifying official on the projects page. Phone (390px) and desktop
// (1280px), every API call mocked with made-up people.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/cp-1-7-signature/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/cp-1-7-signature';
const SIGNED_FILENAME = 'WH-347_PROJ-A_Payroll_1_week_ending_2026-06-13_SIGNED.pdf';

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

const ready: CertifiedReportRecord = {
  id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
  supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
  status: 'ready_for_signature', wd_references: [wd], totals, version: 'v-ready', late_after_report_id: null, late_note: null,
  snapshot_sha256: 'a'.repeat(64), built_at: '2026-06-20T00:00:00Z', built_by_name: 'Sample Admin', ready_at: '2026-06-20T01:00:00Z',
  ready_by_name: 'Sample Admin', stale: false, pdf_format: 'wh347_2025_01', signature: null,
  snapshot: {
    days, totals,
    rows: [{ entry_number: 1, employee_id: 9, worker_name: 'Sample Worker', classification_code: 'CARP', classification_name: 'Carpenter (Form Work Only)',
      apprentice: false, apprentice_level: null, daily, st_hours: '32.0000', ot_hours: zero, basic_rate: '17.4800', basic_rate_display: '17.48',
      ot_rate: null, ot_rate_display: null, cash_in_lieu_total: '40.00', fringe_credit_total: '0.00', project_gross: '599.36', wd_references: [wd] }],
    workers: [{ employee_id: 9, worker_name: 'Sample Worker', worker_identifier: 'XXX-XX-0000',
      all_work: { paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19' }],
        gross: '599.36', net: '549.77', other_net_additions: '0.00',
        deductions: { withholding_tax: '3.74', social_security_tax: '37.16', medicare_tax: '8.69', other: [], total: '49.59' } } }],
  },
};

const signature: CertifiedReportSignature = {
  id: 77, signing_method: 'electronic', signer_name: 'Sample Official', signer_title: 'Payroll Manager', signed_at: '2026-06-20T02:00:00Z',
  statement_boxes: [true, true, true, false, true, true], box5_fringe_benefits: true, form_version: 'wh347_2025_01',
  payload_sha256: 'b'.repeat(64), pdf_sha256: 'c'.repeat(64), pdf_content_type: 'application/pdf',
};
const signed: CertifiedReportRecord = { ...ready, status: 'signed', version: 'v-signed', signature };

const ceremony: CertifiedSigningCeremony = {
  version: 'cp-soc-2026-12', digest: 'd'.repeat(64),
  intro: 'I paid or supervised the payment of the laborers or mechanics working on the above project during the stated time period. I certify the following:',
  boxes: [
    'The payroll information submitted with this statement is correct and complete for the above project during the above period.',
    'All regular payrolls and all other basic records that the contractor is required to maintain for this payroll period are complete and accurate.',
    'The classifications reported for each laborer or mechanic are the classification(s) of work that each worker actually performed.',
    'Any workers paid as apprentices during the above period are duly registered in a bona fide apprenticeship program.',
    'Fringe benefits have been paid in cash and/or to bona fide fringe benefit plans, funds, or programs.',
    'All workers on the project have been paid the full weekly wages earned, other than permissible deductions as defined in 29 CFR part 3.',
  ],
  warning: 'The willful falsification of any of the above statements may subject the contractor or subcontractor to civil or criminal prosecution.',
  notice: 'When you select Sign, you are signing this Statement of Compliance. Your electronic signature counts the same as signing the form in ink.',
  // The report pays $40.00 cash in lieu of fringes, so Box 5 applies and stays marked.
  default_boxes: [true, true, true, false, true, true], box5_required: true, copeland_guard: true,
  official: { id: 3, name: 'Sample Official', title: 'Payroll Manager' }, max_name_length: 120, step_up_minutes: 10,
};

const listingFor = (report: CertifiedReportRecord): CertifiedReportsResponse => ({
  can_manage: true,
  projects: [{ id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true }],
  project: { id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true, next_payroll_sequence_number: 2, starts_on: '2026-06-07' },
  weeks: [
    { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false,
      held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'reported', message: null, report_id: 31, report_label: '#1' },
  ],
  reports: [{ ...report, snapshot: undefined }],
});

const project: CertifiedPayrollProjectRecord = {
  id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', timekeeping_site_id: null, timekeeping_site_name: null,
  contractor_role: 'prime', contract_number: 'SAMPLE-0001', subcontract_number: null, prime_contractor_name: null,
  contracting_agency_name: 'Sample Agency', project_location: null, cwhssa_applicable: true,
  weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate',
  ccpwr_offsets_fringe: false, submission_channel: 'wh347_pdf', requires_no_work_reports: true, starts_on: '2026-06-07',
  subcontract_completed_on: null, prime_contract_completed_on: null, next_payroll_sequence_number: 2, archived_at: null,
  regimes: [{ id: 91, project_id: 5, regime_key: 'federal_dbra', regime_label: 'Federal Davis-Bacon (DBRA)', paid_holidays_per_year_required: 0,
    effective_on: '2026-06-07', ends_on: null, takes_wage_determination: true, wage_determination_count: 1 }],
};

const projects: CertifiedPayrollProjectsResponse = {
  can_manage: true,
  options: {
    regimes: [{ key: 'federal_dbra', label: 'Federal Davis-Bacon (DBRA)', requires_weekly_pay: true, excess_cash_offsets_fringe_allowed: true, paid_holidays_per_year: 0 }],
    sites: [], work_categories: [],
    defaults: { weighted_ot_floor_mode: 'per_classification_wd_floor', excess_cash_fringe_ot_treatment: 'include_full_cash_rate', ccpwr_offsets_fringe: false },
  },
  projects: [project],
};

const officials: CertifyingOfficialsResponse = {
  officials: [{
    id: 3, user_id: 8, name: 'Sample Official', title: 'Payroll Manager', phone: '(555) 555-0100', email: 'official@example.test',
    active: true, designated_at: '2026-06-01T00:00:00Z', designated_by_name: 'Sample Admin', revoked_at: null, revoked_by_name: null, is_you: true,
  }],
  candidates: [{ id: 8, name: 'Sample Official' }, { id: 9, name: 'Sample Admin' }],
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

interface Captured { signBodies: unknown[]; downloads: string[] }

async function mockScreen(page: Page): Promise<Captured> {
  const captured: Captured = { signBodies: [], downloads: [] };
  let current = ready;
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  } }));
  await page.route('**/api/v1/admin/certified_payroll/reports/31/ceremony', (route) => route.fulfill({ json: { ceremony } }));
  await page.route('**/api/v1/admin/certified_payroll/reports/31/sign', (route) => {
    captured.signBodies.push(route.request().postDataJSON());
    current = signed;
    return route.fulfill({ json: { report: signed, signature } });
  });
  await page.route('**/api/v1/admin/certified_payroll/reports/31/pdf', (route) => {
    captured.downloads.push(route.request().url());
    return route.fulfill({
      status: 200, body: Buffer.from('%PDF-1.6\n% sample\n'), contentType: 'application/pdf',
      headers: { 'Content-Disposition': `attachment; filename="${SIGNED_FILENAME}"`, 'Access-Control-Expose-Headers': 'Content-Disposition', 'Cache-Control': 'private, no-store' },
    });
  });
  await page.route('**/api/v1/admin/certified_payroll/reports/31', (route) => route.fulfill({ json: { can_manage: true, report: current } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/reports(\?.*)?$/, (route) => route.fulfill({ json: listingFor(current) }));
  await page.route('**/api/v1/admin/certified_payroll/projects', (route) => route.fulfill({ json: projects }));
  await page.route('**/api/v1/admin/certified_payroll/certifying_officials', (route) => route.fulfill({ json: officials }));
  return captured;
}

for (const viewport of VIEWPORTS) {
  test.describe(`CP-1.7 Statement of Compliance signature at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('the certifying official signs a ready report and downloads the signed WH-347', async ({ page }) => {
      const captured = await mockScreen(page);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      const sign = page.getByRole('button', { name: 'Sign electronically' });
      await expect(sign).toBeVisible();
      await expect(page.getByRole('button', { name: 'Download draft to sign in ink' })).toBeVisible();
      await expectNoSidewaysScroll(page);
      await sign.evaluate((node) => node.scrollIntoView({ block: 'center' }));
      await capture(page, '01-ready-to-sign', viewport.width);

      await sign.click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText(ceremony.intro)).toBeVisible();
      await expect(dialog.getByText('Were fringe benefits paid in cash and/or to bona fide plans, funds or programs? (Box 5)')).toBeVisible();
      await dialog.getByLabel('Type your full name').fill('Sample Official');
      await expect(dialog.getByRole('radio', { name: 'Yes' })).toBeChecked();
      await expect(dialog.getByRole('radio', { name: 'No' })).toBeDisabled();
      await dialog.getByRole('checkbox').check();
      await capture(page, '02-sign-dialog', viewport.width);
      await dialog.getByRole('button', { name: 'Sign' }).click();

      await expect(page.getByText('Signed electronically by Sample Official, Payroll Manager')).toBeVisible();
      await expect(page.getByText(/Fringe benefits paid in cash and\/or to plans \(Box 5\): Yes/)).toBeVisible();
      expect(captured.signBodies).toEqual([{
        version: 'v-ready', ceremony_version: 'cp-soc-2026-12', ceremony_digest: 'd'.repeat(64),
        typed_name: 'Sample Official', title: 'Payroll Manager', box5: true, attested: true,
      }]);
      const download = page.getByRole('button', { name: 'Download signed WH-347' });
      await expect(download).toBeVisible();
      await expect(page.getByRole('button', { name: 'Sign electronically' })).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      await download.evaluate((node) => node.scrollIntoView({ block: 'center' }));
      await capture(page, '03-signed', viewport.width);

      const file = page.waitForEvent('download');
      await download.click();
      expect((await file).suggestedFilename()).toBe(SIGNED_FILENAME);
      expect(captured.downloads).toHaveLength(1);
    });

    test('the ink-signature path asks for the signed scan', async ({ page }) => {
      await mockScreen(page);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      await page.getByRole('button', { name: 'Upload ink-signed scan' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByLabel(/Signed scan/)).toBeAttached();
      await dialog.getByLabel('Type your full name').fill('Sample Official');
      await expect(dialog.getByRole('radio', { name: 'Yes' })).toBeChecked();
      await expect(dialog.getByRole('radio', { name: 'No' })).toBeDisabled();
      await dialog.getByRole('checkbox').check();
      await dialog.getByRole('button', { name: 'Record ink signature' }).click();
      await expect(dialog.getByText('Choose the signed scan to upload.')).toBeVisible();
      await capture(page, '04-ink-signature', viewport.width);
    });

    test('the projects page lists the certifying official', async ({ page }) => {
      await mockScreen(page);
      await page.goto('/companies/1/certified-payroll/projects');
      await expect(page.getByRole('heading', { name: 'Certifying officials' })).toBeVisible();
      await expect(page.getByText('Sample Official, Payroll Manager')).toBeVisible();
      await page.getByRole('button', { name: 'Name an official' }).click();
      await expect(page.getByLabel('Person')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await page.getByRole('heading', { name: 'Certifying officials' }).evaluate((node) => node.scrollIntoView({ block: 'start' }));
      await capture(page, '05-certifying-officials', viewport.width);
    });
  });
}
