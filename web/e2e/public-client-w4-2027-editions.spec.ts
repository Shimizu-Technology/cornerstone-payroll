import { expect, test, type Page, type Route } from '@playwright/test';

// Approval-first client manager recording a paper Form W-4 for review across the 2027 rollover.
// Synthetic data only. Set W4_EVIDENCE_DIR to save the review screenshots.
const companyId = 98;
const employeeId = 601;
const evidenceDir = process.env.W4_EVIDENCE_DIR;

const editions = [
  { year: 2026, available_on: '2026-01-01', exempt_renewal_deadline: '2027-02-16', step3_child_amount: 2200,
    source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf' },
  { year: 2027, available_on: '2026-12-19', exempt_renewal_deadline: '2028-02-15', step3_child_amount: 2300,
    source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf' },
];

function json(route: Route, body: unknown) {
  return route.fulfill({ json: body });
}

async function fixture(page: Page, guamNoonUtc: string) {
  await page.clock.setFixedTime(new Date(guamNoonUtc));
  const company = { id: companyId, name: 'Synthetic Review Co', active: true, pay_frequency: 'biweekly',
    payroll_environment: 'live', workspace_can_write: true, w4_digital_enabled: true, w4_editions: editions };
  const worker = {
    id: employeeId, company_id: companyId, first_name: 'Indigo', last_name: 'Sample', employment_type: 'hourly',
    status: 'active', pay_frequency: 'biweekly', pay_rate: 17.5, hire_date: '2026-03-02', filing_status: 'single',
    allowances: 0, additional_withholding: 0, w4_dependent_credit: 0, w4_step2_multiple_jobs: false,
    w4_step4a_other_income: 0, w4_step4b_deductions: 0, w4_form_version: 2026, w4_effective_on: '2026-03-02',
    address_line1: '200 Example Road', city: 'Hagåtña', state: 'GU', zip: '96910',
    w4_digital_enabled: true, w4_editions: editions,
  };
  await page.route('**/api/v1/**', (route) => json(route, { data: [] }));
  await page.route('**/api/v1/cable_ticket', (route) => json(route, { ticket: 'synthetic-ticket', expires_in: 60 }));
  await page.routeWebSocket(/\/cable\?ticket=/, (socket) => {
    socket.send(JSON.stringify({ type: 'welcome' }));
  });
  await page.route('**/api/v1/auth/me', (route) => json(route, { user: {
    id: 42, email: 'reviewer@example.test', name: 'Reviewer Fixture', role: 'client', company_id: companyId,
    company_name: company.name, home_company_id: companyId, assigned_company_ids: [companyId],
  } }));
  await page.route('**/api/v1/companies', (route) => json(route, { companies: [company], current_company_id: companyId }));
  await page.route('**/api/v1/client/employee_intake_settings**', (route) => json(route, { data: { enabled: false } }));
  await page.route(`**/api/v1/client/employees/${employeeId}`, (route) => json(route, { data: worker }));
}

async function openPaperW4(page: Page, width: number) {
  await page.setViewportSize({ width, height: 900 });
  await page.goto(`/companies/${companyId}/employees/${employeeId}/edit`);
  await page.getByRole('checkbox', { name: /Record a new paper Form W-4/i }).check();
  await expect(page.getByText(/Cornerstone will review the form and choose the starting payroll/i)).toBeVisible();
  return page.getByLabel(/Form edition year/i);
}

for (const width of [390, 1280]) {
  test(`client review offers Form W-4 (2027) from the paper release at ${width}px`, async ({ page }) => {
    await fixture(page, '2026-12-20T02:00:00Z'); // December 20, 2026 in Guam
    const edition = await openPaperW4(page, width);

    await expect(edition.locator('option')).toHaveText(['Form W-4 (2026)', 'Form W-4 (2027)']);
    await expect(edition).toHaveValue('2026');
    await edition.selectOption('2027');
    await page.getByRole('checkbox', { name: /Exempt from income tax withholding/i }).check();
    await expect(page.getByText(/Expires Feb 15, 2028/i)).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);

    if (evidenceDir) {
      await edition.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${evidenceDir}/client-review-edition-2026-12-20-${width}.png`, fullPage: false });
    }
  });

  test(`client review defaults to Form W-4 (2027) after the Guam new year at ${width}px`, async ({ page }) => {
    await fixture(page, '2027-01-02T02:00:00Z'); // January 2, 2027 in Guam
    const edition = await openPaperW4(page, width);

    await expect(edition).toHaveValue('2027');
    if (evidenceDir) {
      await edition.scrollIntoViewIfNeeded();
      await page.screenshot({ path: `${evidenceDir}/client-review-edition-2027-01-02-${width}.png`, fullPage: false });
    }
  });
}
