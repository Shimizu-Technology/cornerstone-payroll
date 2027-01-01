import { expect, test, type Page, type Route } from '@playwright/test';

function json(route: Route, body: unknown): Promise<void> {
  return route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
}

const practiceCopy = {
  payroll_intake_source_types: ['mosa_revel'],
  id: 12, name: 'MoSa Practice', active: true, payroll_environment: 'migration_rehearsal',
  test_workspace: true, practice_portal: true, workspace_can_write: false, test_workspace_purpose: 'sandbox',
  migration_source_company_name: 'MoSa',
};

async function mockPracticeClient(page: Page): Promise<void> {
  await page.route('**/api/v1/auth/me', (route) => json(route, { user: {
    id: 14, email: 'practice@example.test', name: 'Practice Client', role: 'client',
    organization_id: 1, organization_name: 'Cornerstone', company_id: 12,
    company_name: practiceCopy.name, home_company_id: 12, assigned_company_ids: [12],
  } }));
  await page.route('**/api/v1/companies', (route) => json(route, {
    companies: [practiceCopy], can_manage_clients: false, can_view_client_management: false,
    can_switch_company: false, current_company_id: 12,
  }));
  await page.route('**/api/v1/client/pay_periods**', (route) => json(route, {
    pay_periods: [{
      key: 'native:99', record_type: 'native', id: 99, company_id: 12,
      start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-18', status: 'approved',
    }, {
      key: 'native:98', record_type: 'native', id: 98, company_id: 12,
      start_date: '2026-10-19', end_date: '2026-11-01', pay_date: '2026-11-05', status: 'calculated',
    }, {
      key: 'native:91', record_type: 'native', id: 91, company_id: 12,
      start_date: '2026-10-05', end_date: '2026-10-18', pay_date: '2026-10-22', status: 'approved',
      run_purpose: 'regular', includes_base_salary: true, includes_recurring_items: true,
      test_workspace_role: 'baseline', employee_count: 52, total_gross: 65047.21, total_net: 47441.02,
      source: { system: 'cornerstone', label: 'Cornerstone', detail: 'Cornerstone', locked: false },
      capabilities: { view: true },
    }],
    meta: { current_page: 1, per_page: 25, total_count: 1, total_pages: 1, statuses: { approved: 1 }, sources: {}, years: [2026] },
  }));
  await page.route('**/api/v1/client/employees**', (route) => json(route, { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0, per_page: 500 } }));
  await page.route('**/api/v1/client/departments**', (route) => json(route, { data: [] }));
}

for (const viewport of [{ width: 1440, height: 900 }, { width: 390, height: 844 }]) {
  test(`client report catalog and PDF download at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockPracticeClient(page);
    await page.route('**/api/v1/client/reports/**', route => {
      if (route.request().url().includes('_pdf')) return route.fulfill({ contentType: 'application/pdf', headers: { 'Content-Disposition': 'attachment; filename="report.pdf"' }, body: '%PDF-1.4 test' });
      return json(route, { report: null });
    });
    const statement = 'Imported QuickBooks/prior-provider payroll is not included. Excluded $90.00 in Guam income tax.';
    await page.route('**/api/v1/client/reports/tax_summary?**', (route) => json(route, {
      report: { source: { statement: new URL(route.request().url()).searchParams.get('quarter') === '2' ? statement : null } },
    }));
    await page.goto('/reports');
    // Three choices, a year first; the payday list waits under its own choice.
    await expect(page.getByRole('tab', { name: /^A year/ })).toHaveAttribute('aria-selected', 'true');
    await page.getByRole('tab', { name: /^One payday/ }).click();
    await expect(page.getByRole('combobox', { name: 'Pay period' })).toBeVisible();
    await expect(page.getByRole('option', { name: 'Nov 1 – 14, 2026' })).toHaveCount(0);
    await expect(page.getByRole('option', { name: 'Oct 19 – Nov 1, 2026' })).toHaveCount(0);
    await page.getByRole('tab', { name: /^A year/ }).click();
    await page.getByText('Tax and accounting reports', { exact: true }).click();
    await page.getByRole('combobox', { name: 'Quarter' }).selectOption('2');
    const payrollScope = page.getByText(statement);
    await expect(payrollScope).toHaveCount(2);
    await expect(payrollScope.first()).toBeVisible();
    await expect(payrollScope.last()).toBeVisible();
    await page.getByRole('combobox', { name: 'Quarter' }).selectOption('1');
    await expect(payrollScope).toHaveCount(0);
    await page.getByRole('tab', { name: /^One payday/ }).click();
    await expect(page.getByText('Deductions & Contributions', { exact: true })).toBeVisible();
    await page.getByRole('button', { name: 'Download Payroll Summary by Employee' }).click();
    const download = page.waitForEvent('download');
    await page.getByRole('menuitem', { name: /PDF/ }).click();
    const file = await download;
    expect(file.suggestedFilename()).toBe('payroll_summary_by_employee.pdf');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  });
  test(`employee-list failure and retry preserve report downloads at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockPracticeClient(page);
    let employeeRequests = 0;
    await page.route('**/api/v1/client/employees**', route => {
      employeeRequests += 1;
      if (employeeRequests === 1) return route.fulfill({ status: 503, contentType: 'application/json', body: JSON.stringify({ error: 'Employees unavailable' }) });
      return json(route, { data: [{ id: 42, first_name: 'Ana', last_name: 'Perez' }], meta: { total_pages: 1 } });
    });
    await page.route('**/api/v1/client/reports/**', route => {
      if (route.request().url().includes('_pdf')) return route.fulfill({ contentType: 'application/pdf', headers: { 'Content-Disposition': 'attachment; filename="report.pdf"' }, body: '%PDF-1.4 test' });
      return json(route, { report: null });
    });
    await page.goto('/reports');
    await page.getByRole('tab', { name: /^One employee/ }).click();
    await expect(page.getByText(/Employee reports are unavailable/)).toBeVisible();
    await page.getByRole('tab', { name: /^One payday/ }).click();
    await page.getByRole('button', { name: 'Download Payroll Summary by Employee' }).click();
    const download = page.waitForEvent('download');
    await page.getByRole('menuitem', { name: /PDF/ }).click();
    await download;
    await page.getByRole('tab', { name: /^One employee/ }).click();
    await page.getByRole('button', { name: 'Retry loading employees' }).click();
    await page.getByRole('combobox', { name: 'Report employee' }).selectOption('42');
    await expect(page.getByRole('button', { name: 'Download Employee Pay History' })).toBeEnabled();
    await expect(page.getByText(/Employee reports are unavailable/)).toHaveCount(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  });

}
