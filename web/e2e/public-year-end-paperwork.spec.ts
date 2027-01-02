import { expect, test, type Page } from '@playwright/test';
import type { YearEndDocument, YearEndPerson } from '../src/lib/year-end';

const company = { id: 7, name: 'Demo Clockwork Bakery', active: true, demo: true };
const permissions = { can_record_decision: true, can_mark_ready: true, can_acknowledge: true };
const employee = (id: number): YearEndPerson => ({
  employee_id: id, name: `Demo Worker ${id}`, kind: 'employee', missing_fields: [],
  printed_name: [`Demo P. Worker ${id}`], printed_address: ['100 Sample Street', 'Demo City, GU 96910'],
  tax_id_type: 'SSN', tax_id_last4: '0100',
  address_line1: '100 Sample Street', address_line2: null, city: 'Demo City', state: 'GU', zip: '96910',
  edit_path: `/companies/7/employees/${id}/edit`,
});
const contractor: YearEndPerson = {
  ...employee(70), name: 'Demo Contractor', kind: 'contractor', printed_name: ['Demo Sample Services'],
  tax_id_type: 'EIN', tax_id_last4: '0200', w9_on_file: true,
};
const document = (key: string, title: string, extra: Partial<YearEndDocument> = {}): YearEndDocument => ({
  key, title, description: 'Download a copy for this demo company.', detail: '', format: 'pdf',
  contains_full_ssn: false, draft: false, available: true, unavailable_reason: null,
  download: { path: '/admin/reports/demo', params: { year: 2026 } },
  ...extra,
});
const documents = [
  document('w2_employee_copies', 'Employee copies (B and C)', { description: 'Print and give one to each employee.' }),
  document('form_1099_recipient_copies', '1099-NEC for each contractor (Copy B)', { description: 'Print and give one to each contractor.' }),
  document('w2_drt_copy_1', 'Copy 1 for Guam DRT', { contains_full_ssn: true, description: 'Keep this copy with your filing records.' }),
  document('w2_efile', 'W-2 e-file (SSA and GuamTax)', { format: 'txt', contains_full_ssn: true, missing_firm_fields: ['bso_user_id'] }),
  document('form_1099_pub1220', '1099 e-file for GuamTax', { format: 'txt', available: false, missing_transmitter_code: true }),
  document('form_1099_pub1220', 'Draft 1099 e-file for GuamTax', {
    format: 'txt', draft: true, missing_firm_fields: ['contact_name', 'contact_phone'], draft_confirmation: 'Check this test file before filing.',
  }),
];

async function mockStaff(page: Page, ready: boolean) {
  await page.route('**/api/v1/**', (route) => route.fulfill({ json: { data: [] } }));
  await page.route('**/api/v1/auth/me', (route) => route.fulfill({ json: { user: {
    id: 1, name: 'Demo Reviewer', email: 'reviewer@example.test', role: 'super_admin', organization_id: 1, company_id: 7,
  } } }));
  await page.route('**/api/v1/companies', (route) => route.fulfill({ json: {
    companies: [company], current_company_id: 7, can_switch_company: false,
  } }));
  await page.route('**/api/v1/admin/companies/7', (route) => route.fulfill({ json: { company: {
    ...company, editable_fields: ['name', 'ein', 'address_line1'],
  } } }));
  await page.route('**/api/v1/admin/filing_submitter', (route) => route.fulfill({ json: {
    exists: true, missing_fields: ['contact_name', 'contact_phone'],
  } }));
  await page.route('**/api/v1/admin/employee_tax_forms?*', (route) => route.fulfill({ json: {
    documents: [], can_post: false, w2_delivery: null,
  } }));
  await page.route('**/api/v1/admin/year_end/box12_classifications?*', (route) => route.fulfill({ json: { data: {
    employees: [], csv_preview_rows: [], methods: [], can_review: false,
    summary: { unresolved_tip_employees: 0, unresolved_overtime_employees: 0, total_box12_tp: 0, total_box12_tt: 0, stale_classification_count: 0 },
  } } }));
  await page.route('**/api/v1/admin/year_end/checklist?*', (route) => route.fulfill({ json: { data: {
    company, tax_year: 2026, status: 'ready', issue_count: 0, next_step: null, files_w2: true, files_1099: true, permissions,
    steps: [
      { key: 'employer', number: 2, title: 'Employer details', status: 'done', summary: 'EIN, address and contact details are complete.', issues: [],
        data: { name: company.name, ein: '00-0000000', printed_ein: '00-0000000', address_line1: '100 Sample Street',
          city: 'Demo City', state: 'GU', zip: '96910', printed_address: ['100 Sample Street', 'Demo City, GU 96910'] } },
      { key: 'people', number: 3, title: 'Employees and payees', status: 'done', issues: [],
        summary: 'Nothing is missing. Check the names and numbers below against the paperwork.',
        data: { employees: [], contractors: [], one_off_payees: [],
          people_for_forms: [...Array.from({ length: 60 }, (_, i) => employee(i + 1)), contractor],
          w2_employee_count: 60, contractor_count: 1 } },
      { key: 'print_and_file', number: 9, title: 'Print and file', status: 'available', summary: 'The 2026 forms are ready. Download each document below.',
        issues: [], data: { final: true, documents } },
    ],
  } } }));
  const taxConfig = (year: number, active: boolean, usable: boolean) => ({
    id: year, tax_year: year, updated_at: '2026-12-01T00:00:00Z', ss_wage_base: 180_000, is_active: active,
    verification_status: usable ? 'verified' : 'draft', usable_for_payroll: usable, filing_statuses: [],
    payroll_hold_reason: usable ? null : `Import the final IRS withholding tables for ${year}.`,
  });
  await page.route('**/api/v1/admin/tax_configs', (route) => route.fulfill({ json: {
    tax_configs: [taxConfig(2027, false, ready), taxConfig(2026, true, true)],
  } }));
  await page.route('**/api/v1/admin/annual_retirement_limits', (route) => route.fulfill({ json: { data: [
    { id: 1, tax_year: 2026, elective_deferral_limit: 20_000, catch_up_limit: 5_000,
      enhanced_catch_up_limit: 10_000, source_name: 'Demo limit values' },
  ] } }));
}

for (const width of [390, 1280]) {
  test(`checks year-end forms against the paperwork at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await mockStaff(page, true);
    await page.goto('/companies/7/year-end?year=2026');

    const employer = page.getByRole('region', { name: /Employer details/ });
    await employer.getByRole('button', { name: 'Show Employer details' }).click();
    await expect(employer.getByRole('link', { name: 'Edit legal name' })).toHaveAttribute('href', '/settings/clients?edit=7#name');
    await expect(employer.getByRole('link', { name: 'Edit EIN' })).toHaveAttribute('href', '/settings/clients?edit=7#ein');
    await expect(employer.getByRole('link', { name: 'Edit address' })).toHaveAttribute('href', '/settings/clients?edit=7#address_line1');
    await employer.getByRole('button', { name: 'Hide Employer details' }).click();

    const people = page.getByRole('region', { name: /Employees and payees/ });
    const toggle = people.getByRole('button', { name: 'Show Employees and payees' });
    await toggle.focus();
    await page.keyboard.press('Enter');
    await expect(people.getByText('Details entered', { exact: true })).toBeVisible();
    await expect(people.getByText('Demo P. Worker 1', { exact: true })).toBeVisible();
    await expect(people.getByText('Demo P. Worker 21', { exact: true })).toHaveCount(0);
    await people.getByRole('button', { name: 'Show all 61' }).click();
    await expect(people.getByText('Demo Sample Services', { exact: true })).toBeVisible();
    await expect(people.getByText(/EIN ending in 0200/)).toBeVisible();
    await expect(people.getByText('W-9 on file', { exact: true })).toBeVisible();
    await expect(people.getByRole('link', { name: 'Open Demo Contractor' })).toBeVisible();
    await people.getByRole('button', { name: 'Hide Employees and payees' }).click();

    await page.getByRole('link', { name: 'Print and file', exact: true }).click();
    const printing = page.getByRole('region', { name: /Step 9: Print and file/ });
    const heading = printing.getByRole('heading', { name: 'Step 9: Print and file' });
    await expect.poll(() => heading.evaluate((element, desktop) => {
      const header = window.document.querySelector(desktop ? '[data-page-header]' : '[data-app-top-bar]');
      return element.getBoundingClientRect().top - (header?.getBoundingClientRect().bottom ?? 0);
    }, width === 1280)).toBeGreaterThan(0);
    await expect(printing.getByRole('button', { name: 'Download W-2s for employees (PDF)' })).toBeEnabled();
    await expect(printing.getByRole('button', { name: 'Download draft 1099 e-file for GuamTax' })).toHaveCount(0);
    await expect(printing.getByText('Needs your firm’s e-file details')).toHaveCount(3);
    await expect(printing.getByText(/1099 files and Form 1096 need: Guam e-file code \(TCC\), contact name, contact phone/)).toBeVisible();
    await expect(printing.getByText(/W-2 files need: Social Security login ID \(BSO\)/)).toBeVisible();
    await expect(printing.getByRole('button', { name: 'Download W-2 Copy 1 (PDF)' })).toHaveCount(0);
    await printing.getByText('Keep for your records').click();
    await expect(printing.getByRole('button', { name: 'Download W-2 Copy 1 (PDF)' })).toBeVisible();
    expect(await page.evaluate(() => window.document.documentElement.scrollWidth - innerWidth)).toBe(0);
  });

  test(`identifies payroll-ready tax tables by the Guam year at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    await page.clock.setFixedTime(new Date('2026-12-31T15:00:00Z')); // Jan 1 in Guam.
    await mockStaff(page, true);
    await page.goto('/settings/tax-config');
    await expect(page.getByText('Used for paydays in 2027', { exact: true }).filter({ visible: true })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Activate', exact: true })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'View details', exact: true })).toHaveCount(2);
    const taxYears = await page.getByRole('heading', { name: 'Tax years', exact: true }).boundingBox();
    const retirement = await page.getByRole('heading', { name: '401(k) limits for 2027' }).boundingBox();
    // The year in use comes first, then the list of every year.
    expect(retirement!.y).toBeLessThan(taxYears!.y);
    expect(await page.evaluate(() => window.document.documentElement.scrollWidth - innerWidth)).toBe(0);

    await mockStaff(page, false);
    await page.reload();
    await expect(page.getByText('The 2027 tax tables are not ready for payroll.')).toBeVisible();
    await expect(page.getByRole('alert').getByText('Import the final IRS withholding tables for 2027.')).toBeVisible();
  });
}
