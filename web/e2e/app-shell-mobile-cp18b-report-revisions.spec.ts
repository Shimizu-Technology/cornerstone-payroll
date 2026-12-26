import { expect, test, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type {
  CertifiedReportRecord,
  CertifiedReportRow,
  CertifiedReportSignature,
  CertifiedReportsResponse,
} from '../src/services/certified-payroll';

// CP-1.8b: revising a signed weekly certified report on a demo company (the
// module is dark for real companies): the notice that a supplemental
// correction needs a revision, a pay correction revision, and a label
// revision with amounts unchanged. Phone (390px) and desktop (1280px), every
// API call mocked with made-up people.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/cp-1-8b-revisions/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/cp-1-8b-revisions';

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
const NOTICE = 'A paycheck on this report has a supplemental correction the report doesn\'t show. Build a pay correction revision once the corrected pay is committed.';

const signature: CertifiedReportSignature = {
  id: 77, signing_method: 'electronic', signer_name: 'Sample Official', signer_title: 'Payroll Manager', signed_at: '2026-06-20T02:00:00Z',
  statement_boxes: [true, true, true, false, true, true], box5_fringe_benefits: true, form_version: 'wh347_2025_01',
  payload_sha256: 'b'.repeat(64), pdf_sha256: 'c'.repeat(64), pdf_content_type: 'application/pdf',
};

const allWork = {
  paycheck_covers: [{ start_date: '2026-06-07', end_date: '2026-06-13', pay_date: '2026-06-19' }],
  gross: '599.36', net: '549.77', other_net_additions: '0.00',
  deductions: { withholding_tax: '3.74', social_security_tax: '37.16', medicare_tax: '8.69', other: [], total: '49.59' },
};

const signed: CertifiedReportRecord = {
  id: 31, project_id: 5, project_code: 'PROJ-A', label: '#1', payroll_sequence_number: 1, revision_number: 0, revision_reason: null,
  supersedes_report_id: null, week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', no_work_performed: false, final_report: false,
  status: 'signed', wd_references: [wd], totals, version: 'v-signed', late_after_report_id: null, late_note: null,
  revision_kind: null, revision_note: null, correction_notice: NOTICE,
  snapshot_sha256: 'a'.repeat(64), built_at: '2026-06-20T00:00:00Z', built_by_name: 'Sample Admin', ready_at: '2026-06-20T01:00:00Z',
  ready_by_name: 'Sample Admin', stale: true, pdf_format: 'wh347_2025_01', signature,
  snapshot: {
    days, totals, wd_references: [wd],
    rows: [{ entry_number: 1, employee_id: 9, worker_name: 'Sample Worker', classification_id: 2, classification_code: 'CARP',
      classification_name: 'Carpenter (Form Work Only)', apprentice: false, apprentice_level: null, daily, st_hours: '32.0000', ot_hours: zero,
      basic_rate: '17.4800', basic_rate_display: '17.48', ot_rate: null, ot_rate_display: null, cash_in_lieu_total: '40.00',
      fringe_credit_total: '0.00', project_gross: '599.36', wd_references: [wd] }],
    workers: [{ employee_id: 9, worker_name: 'Sample Worker', worker_identifier: 'XXX-XX-0000', all_work: allWork }],
  },
};

// The pay correction revision: the original paycheck plus a $25.00 supplemental bonus.
const corrected: CertifiedReportRecord = {
  ...signed, id: 32, label: '#1 (Revision 1)', revision_number: 1, revision_reason: 'Missed safety bonus paid on a corrective paycheck',
  supersedes_report_id: 31, status: 'draft', version: 'v-rev1', signature: null, stale: false, correction_notice: null, revision_kind: 'correction',
  revision_note: 'Revised report: revision 1 of payroll #1 replaces revision 0, with corrected pay.', ready_at: null, ready_by_name: null,
  snapshot: {
    ...signed.snapshot!,
    workers: [{ ...signed.snapshot!.workers[0], all_work: {
      ...allWork, gross: '624.36', net: '571.38',
      deductions: { ...allWork.deductions, withholding_tax: '5.38', social_security_tax: '38.71', medicare_tax: '9.05', total: '52.98' },
      corrections: [{ payroll_item_id: 412, corrects_payroll_item_id: 405, pay_date: '2026-06-26', gross: '25.00', total_deductions: '3.39', net: '21.61' }],
    } }],
  },
};

const superseded: CertifiedReportRecord = { ...signed, status: 'superseded', stale: false, correction_notice: null };

const listingFor = (reports: CertifiedReportRecord[], message: string | null): CertifiedReportsResponse => ({
  can_manage: true,
  projects: [{ id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true }],
  project: { id: 5, code: 'PROJ-A', name: 'Harbor Road Resurfacing', status: 'active', requires_no_work_reports: true, next_payroll_sequence_number: 2, starts_on: '2026-06-07' },
  weeks: [
    { week_starting_on: '2026-06-07', week_ending_on: '2026-06-13', first_day: '2026-06-07', last_day: '2026-06-13', partial: false,
      held_ranges: [{ start: '2026-06-07', end: '2026-06-13' }], state: 'reported', message, report_id: reports[0].id, report_label: reports[0].label },
  ],
  reports: reports.map((report) => ({ ...report, snapshot: undefined })),
});

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: true });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

async function mockScreen(page: Page, revision: CertifiedReportRecord): Promise<unknown[]> {
  const bodies: unknown[] = [];
  let revised = false;
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  } }));
  await page.route('**/api/v1/admin/certified_payroll/reports/31/revise', (route) => {
    bodies.push(route.request().postDataJSON());
    revised = true;
    return route.fulfill({ status: 201, json: { report: revision } });
  });
  await page.route('**/api/v1/admin/certified_payroll/reports/32', (route) => route.fulfill({ json: { can_manage: true, report: revision } }));
  await page.route('**/api/v1/admin/certified_payroll/reports/31', (route) => route.fulfill({ json: { can_manage: true, report: revised ? superseded : signed } }));
  await page.route(/\/api\/v1\/admin\/certified_payroll\/reports(\?.*)?$/, (route) => route.fulfill({
    json: revised ? listingFor([revision, superseded], null) : listingFor([signed], NOTICE),
  }));
  return bodies;
}

for (const viewport of VIEWPORTS) {
  test.describe(`CP-1.8b report revisions at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('a signed report says it needs a revision and is revised with the corrected pay', async ({ page }) => {
      const bodies = await mockScreen(page, corrected);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      await expect(page.getByRole('status').filter({ hasText: NOTICE })).toBeVisible();
      await page.getByRole('button', { name: 'Revise this report' }).click();
      const form = page.getByRole('form', { name: 'Revise report #1' });
      await expect(form.getByRole('radio', { name: /Pay was corrected/ })).toBeChecked();
      await form.getByLabel('Reason (printed on the form)').fill('Missed safety bonus paid on a corrective paycheck');
      await expectNoSidewaysScroll(page);
      await form.evaluate((node) => node.scrollIntoView({ block: 'start' }));
      await capture(page, '01-pay-correction-form', viewport.width);

      await form.getByRole('button', { name: 'Build revision' }).click();
      await expect(page.getByText('#1 (Revision 1) is a draft. Check it, mark it ready and sign it again.')).toBeVisible();
      expect(bodies).toEqual([{ version: 'v-signed', reason: 'Missed safety bonus paid on a corrective paycheck', kind: 'correction' }]);

      await page.getByRole('button', { name: /Report #1 \(Revision 1\) · week of/ }).click();
      await expect(page.getByText('Revised report: revision 1 of payroll #1 replaces revision 0, with corrected pay.')).toBeVisible();
      await expect(page.getByText('Gross $624.36 · Deductions $52.98 · Net $571.38')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await page.getByText('Revised report: revision 1').evaluate((node) => node.scrollIntoView({ block: 'start' }));
      await capture(page, '02-pay-correction-revision', viewport.width);
    });

    test('a label revision keeps every amount and sends only the changed labels', async ({ page }) => {
      const labelled: CertifiedReportRecord = {
        ...signed, id: 32, label: '#1 (Revision 1)', revision_number: 1, revision_reason: 'Classification code and WD modification were wrong',
        supersedes_report_id: 31, status: 'draft', version: 'v-rev1', signature: null, stale: false, correction_notice: null, revision_kind: 'non_money',
        revision_note: 'Revised report: revision 1 of payroll #1 replaces revision 0. Labels or the statement were corrected; amounts are unchanged.',
        wd_references: [{ ...wd, modification_number: '2' }],
        snapshot: { ...signed.snapshot!, rows: [{ ...signed.snapshot!.rows[0], classification_code: 'CARP-F', classification_name: 'Carpenter (Form Work)' }] },
      };
      const bodies = await mockScreen(page, labelled);
      await page.goto('/companies/1/certified-payroll/reports');
      await page.getByRole('button', { name: /Report #1 · week of/ }).click();
      await page.getByRole('button', { name: 'Revise this report' }).click();
      const form = page.getByRole('form', { name: 'Revise report #1' });
      await form.getByRole('radio', { name: /Labels or the statement only/ }).check();
      await form.getByLabel('Code (now CARP)').fill('CARP-F');
      await form.getByLabel('Name for CARP').fill('Carpenter (Form Work)');
      await form.getByLabel('GU20260010 (now Mod 1)').fill('2');
      await form.getByLabel('Reason (printed on the form)').fill('Classification code and WD modification were wrong');
      await expectNoSidewaysScroll(page);
      await form.evaluate((node) => node.scrollIntoView({ block: 'start' }));
      await capture(page, '03-label-revision-form', viewport.width);

      await form.getByRole('button', { name: 'Build revision' }).click();
      await expect(page.getByText('#1 (Revision 1) is a draft. Check it, mark it ready and sign it again.')).toBeVisible();
      expect(bodies).toEqual([{
        version: 'v-signed', reason: 'Classification code and WD modification were wrong', kind: 'non_money',
        labels: {
          classifications: [{ classification_id: 2, code: 'CARP-F', name: 'Carpenter (Form Work)' }],
          wd_modifications: [{ ...wd, corrected_modification_number: '2' }],
          worker_identifiers: [],
        },
      }]);
      await page.getByRole('button', { name: /Report #1 \(Revision 1\) · week of/ }).click();
      await expect(page.getByText(/amounts are unchanged/)).toBeVisible();
      await expect(page.getByText('GU20260010 Mod 2')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await page.getByText(/amounts are unchanged/).evaluate((node) => node.scrollIntoView({ block: 'start' }));
      await capture(page, '04-label-revision', viewport.width);
    });
  });
}
