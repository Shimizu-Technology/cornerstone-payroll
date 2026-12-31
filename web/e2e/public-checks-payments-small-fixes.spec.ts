import { expect, test, type Page } from '@playwright/test';

// Checks & payments: a Payments list that fails to load, a GRT check in the
// register, a failed register export, and a voided check in the register, against a mocked API with made-up
// records. Set EVIDENCE_DIR to also save the screenshots.
const evidenceDir = process.env.EVIDENCE_DIR;

const base = {
  company_id: 1, line_items: [], voided: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  version: '2026-12-01T00:00:00.000000Z', payment_method: 'check', print_count: 0, edit_count: 0, created_by_name: 'Demo Admin',
  issued_outside_app: false, pay_period_id: null, payment_period_type: 'none',
};
const payments = [
  { ...base, id: 71, check_number: '1039', payable_to: 'Saltwind Tax Office (demo)', amount: 318.4, check_type: 'grt',
    payment_date: '2026-12-18', check_status: 'pending', list_status: 'draft' },
  { ...base, id: 72, check_number: '1038', payable_to: 'Island Freight Demo', amount: 84.5, check_type: 'vendor',
    payment_date: '2026-12-12', check_status: 'pending', list_status: 'draft' },
];
const row = (payment: typeof payments[number]) => ({
  source_type: 'non_employee_check', source_id: payment.id, check_type: payment.check_type, pay_period_id: null, check_number: payment.check_number,
  previous_check_numbers: [], payee: payment.payable_to, amount: payment.amount.toFixed(2), register_date: payment.payment_date, status: 'unprepared',
  reconciliation_status: 'outstanding', issue_state: 'planned', issue_state_on: payment.payment_date, issued_on: null, issued_by: null,
  issuance_method: 'payment_confirmation', issuance_reference: null, issued_outside_app: false, latest_reconciliation_event: null,
});
const register = {
  from: '2026-01-01', to: '2026-12-19', rows: payments.map(row),
  summary: { count: 2, amount: '402.9', active_amount: '402.9', voided_count: 0, reconciled_count: 0, outstanding_count: 2, action_required_count: 0,
    by_status: {
      unprepared: { count: 2, amount: '402.9' }, prepared: { count: 0, amount: '0.0' }, issued: { count: 0, amount: '0.0' },
      cleared: { count: 0, amount: '0.0' }, replacement_required: { count: 0, amount: '0.0' }, voided: { count: 0, amount: '0.0' },
      not_reconcilable: { count: 0, amount: '0.0' },
    } },
  pagination: { page: 1, per_page: 25, total_count: 2, total_pages: 1, next_page: null },
};
// A check voided before it went out: the register says Voided, never
// "Planned … · not issued yet".
const voidedRegister = {
  ...register,
  rows: [{ ...row(payments[1]), source_id: 73, check_number: '1037', payee: 'Coral Bay Rentals Demo', amount: '212.00',
    // Voided checks count as reconciled (check_register_service.rb), dated inside the register's range.
    register_date: '2026-12-16', status: 'voided', reconciliation_status: 'reconciled', issue_state_on: '2026-12-16' }, ...register.rows],
  summary: { ...register.summary, count: 3, amount: '614.9', voided_count: 1, reconciled_count: 1,
    by_status: { ...register.summary.by_status, voided: { count: 1, amount: '212.0' } } },
  pagination: { ...register.pagination, total_count: 3 },
};
const liabilities = {
  company_id: 1, as_of: '2026-12-19', obligations: [], payments: [],
  totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, unreserved_amount: 0, overdue_count: 0 },
};

async function mockApi(page: Page, state: { failList: boolean; failExport: boolean; voided?: boolean; released?: boolean }) {
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname;
    if (request.method() !== 'GET') return route.fulfill({ status: 405, json: { error: 'Read only' } });
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Demo Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['payroll_operations', 'use_printer_profiles'],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Harbor Finch Demo', active: true, client_capabilities: [] }], can_switch_company: false, current_company_id: 1 } });
    if (path.endsWith('/non_employee_checks/next_check_number')) return route.fulfill({ json: { suggested_check_number: '1040', next_check_number: 1040 } });
    if (path.endsWith('/non_employee_checks')) {
      if (state.failList) return route.fulfill({ status: 503, json: { error: 'Service unavailable' } });
      const page = Number(url.searchParams.get('page') ?? 1);
      return route.fulfill({ json: { non_employee_checks: page === 1 ? payments : [payments[1]],
        summary: { count: 26, active_count: 26, active_amount: 8412.37 },
        pagination: { page, per_page: 25, total_count: 26, total_pages: 2, next_page: page === 1 ? 2 : null } } });
    }
    if (path.endsWith('/check_register/export')) {
      if (state.failExport) return route.fulfill({ status: 503, json: { error: 'The export service is unavailable right now.' } });
      return route.fulfill({ status: 200, contentType: 'text/csv', body: 'a,b\n' });
    }
    if (path.endsWith('/check_register')) {
      if (!state.released) return route.fulfill({ json: { check_register: state.voided ? voidedRegister : register } });
      const release = { ...voidedRegister.rows[0], source_type: 'payroll_item', pay_period_id: 12, check_number: null,
        payee: 'Example Employee (demo)', number_release: { number: '01037', reused_path: '/companies/1/pay-runs/13/checks?check=74' } };
      return route.fulfill({ json: { check_register: { ...voidedRegister, rows: [release, ...register.rows] } } });
    }
    if (path.includes('/remittance_recording')) return route.fulfill({ status: 404, json: { error: 'Not enabled' } });
    if (path.endsWith('/payroll_liability_center')) return route.fulfill({ json: { payroll_liability_center: liabilities } });
    return route.fulfill({ json: {} });
  });
}

async function shot(page: Page, name: string) {
  const width = page.viewportSize()?.width ?? 0;
  const sideways = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(sideways, 'no sideways scrolling').toBeLessThanOrEqual(1);
  if (evidenceDir) await page.screenshot({ path: `${evidenceDir}/${name}-${width}.png`, animations: 'disabled' });
}

for (const viewport of [{ width: 1280, height: 900 }, { width: 390, height: 844 }]) {
  test.describe(`at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('shows a released number beside ordinary register rows', async ({ page }) => {
      await mockApi(page, { failList: false, failExport: false, released: true });
      await page.goto('/checks-payments?tab=register');
      const link = page.getByRole('link', { name: 'Reused by another check' });
      await expect(link).toHaveAttribute('href', '/companies/1/pay-runs/13/checks?check=74');
      await expect(page.getByText('Check #01037')).toBeVisible();
      await expect(page.getByText('#1039', { exact: true })).toBeVisible();
      await link.scrollIntoViewIfNeeded();
      if (process.env.P250_RELEASE_EVIDENCE) {
        await page.screenshot({
          path: `${process.env.P250_RELEASE_EVIDENCE}/register-${viewport.width}.png`,
          animations: 'disabled',
        });
      }
    });

    test('a Payments list that fails to load offers Try again and hides the old count and total', async ({ page }) => {
      const state = { failList: false, failExport: false };
      await mockApi(page, state);
      await page.goto('/checks-payments');
      await expect(page.getByText(/26 payments · \$8,412\.37 total/)).toBeVisible();

      state.failList = true;
      await page.getByRole('button', { name: /Older/ }).click();
      const problem = page.getByText('The payments list didn’t load, so what’s below may be out of date.');
      await expect(problem).toBeVisible();
      await expect(page.getByText('Count and total not available until the list loads.')).toBeVisible();
      await expect(page.getByText(/26 payments/)).toBeHidden();
      await problem.scrollIntoViewIfNeeded();
      await shot(page, 'payments-list-failed');

      state.failList = false;
      await page.getByRole('button', { name: 'Try again' }).click();
      await expect(page.getByText(/26 payments · \$8,412\.37 total/)).toBeVisible();
      await expect(problem).toBeHidden();
    });

    test('the register names a GRT check GRT, and a failed export says so with its own retry', async ({ page }) => {
      const state = { failList: false, failExport: true };
      await mockApi(page, state);
      await page.goto('/checks-payments?tab=register');
      const grtRow = page.getByText('Saltwind Tax Office (demo)').locator('xpath=ancestor::div[contains(@class, "grid")][1]');
      await expect(grtRow.getByText('GRT', { exact: true })).toBeVisible();
      await expect(page.getByText('Other payment', { exact: true })).toHaveCount(0);

      await page.getByRole('button', { name: /Export CSV/ }).click();
      const failed = page.getByText(/The CSV export didn’t finish, so nothing was downloaded\./);
      await expect(failed).toBeVisible();
      await expect(page.getByText(/The check register didn’t load/)).toBeHidden();
      await expect(page.getByRole('button', { name: 'Try the export again' })).toBeVisible();
      await failed.scrollIntoViewIfNeeded();
      await shot(page, 'register-grt-and-export-failed');
    });

    test('a voided check in the register says Voided, not planned or not issued yet', async ({ page }) => {
      await mockApi(page, { failList: false, failExport: false, voided: true });
      await page.goto('/checks-payments?tab=register');
      const voidedRow = page.getByText('Coral Bay Rentals Demo').locator('xpath=ancestor::div[contains(@class, "grid")][1]');
      await expect(voidedRow.getByText('Voided', { exact: true })).toBeVisible();
      await expect(voidedRow.getByText(/not issued yet/)).toHaveCount(0);
      await expect(voidedRow.getByText(/^Planned/)).toHaveCount(0);
      // No empty middle cell on a phone: it would double the gap.
      if (viewport.width < 1024) await expect(voidedRow.getByTestId('register-row-no-details')).toBeHidden();
      // A check still to go out keeps its planned line.
      const plannedRow = page.getByText('Island Freight Demo').locator('xpath=ancestor::div[contains(@class, "grid")][1]');
      await expect(plannedRow.getByText(/Planned .* · not issued yet/)).toBeVisible();
      await voidedRow.scrollIntoViewIfNeeded();
      await shot(page, 'register-voided-check');
    });
  });
}
