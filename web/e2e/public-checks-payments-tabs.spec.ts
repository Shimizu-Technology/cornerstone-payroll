import { expect, test, type Page } from '@playwright/test';

// Checks & payments tabs, against a mocked API with made-up records.
// Set EVIDENCE_DIR to also save the screenshots.
const evidenceDir = process.env.EVIDENCE_DIR;

const base = {
  company_id: 1, line_items: [], voided: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  version: '2026-12-01T00:00:00.000000Z', payment_method: 'check', print_count: 0, edit_count: 0, created_by_name: 'Demo Admin',
  issued_outside_app: false,
};
const payments = [
  { ...base, id: 61, pay_period_id: 5, check_number: '04120', payable_to: 'Treasurer of Guam', amount: 412.4, check_type: 'tax_deposit',
    payment_period_type: 'pay_period', liability_payment: true, liability_allocated_amount: 412.4, payment_date: '2026-12-15', check_status: 'paid', list_status: 'paid',
    printed_at: '2026-12-14T01:00:00Z', print_count: 1, printed_by_name: 'Demo Admin', paid_at: '2026-12-15T02:00:00Z', paid_by_name: 'Demo Admin',
    pay_period: { id: 5, start_date: '2026-11-16', end_date: '2026-11-30', pay_date: '2026-12-05' },
    payer: { kind: 'client', label: 'Client', name: 'Harbor Finch Demo' } },
  { ...base, id: 62, pay_period_id: null, check_number: '04121', payable_to: 'Island Freight Demo', amount: 84.5, check_type: 'vendor',
    payment_period_type: 'none', payment_date: '2026-12-12', check_status: 'printed', list_status: 'printed',
    printed_at: '2026-12-12T01:00:00Z', print_count: 1, printed_by_name: null },
  { ...base, id: 63, pay_period_id: null, check_number: null, payable_to: 'Coral Office Supply Demo', amount: 42, check_type: 'vendor',
    payment_period_type: 'none', payment_date: '2026-12-10', check_status: 'pending', list_status: 'draft' },
];
// Older than anything on the first page: a deep link opens it on its own.
const older = { ...base, id: 64, pay_period_id: null, check_number: '03990', payable_to: 'Treasurer of Guam', amount: 3156.77, check_type: 'grt',
  payment_period_type: 'month', tax_year: 2026, tax_month: 8, payment_date: '2026-09-20', check_status: 'paid', list_status: 'paid',
  printed_at: '2026-09-19T01:00:00Z', print_count: 1, printed_by_name: null, paid_at: '2026-09-20T02:00:00Z', paid_by_name: 'Demo Admin', payer: null };

const register = {
  from: '2026-01-01', to: '2026-12-18',
  rows: [
    { source_type: 'non_employee_check', source_id: 62, pay_period_id: null, check_number: '04121', previous_check_numbers: [],
      payee: 'Island Freight Demo', amount: '84.50', register_date: '2026-12-12', status: 'prepared', reconciliation_status: 'outstanding',
      issue_state: 'printed', issue_state_on: '2026-12-12', issued_on: null, issued_by: null, issuance_method: 'payment_confirmation',
      issuance_reference: null, issued_outside_app: false, latest_reconciliation_event: null },
    { source_type: 'non_employee_check', source_id: 61, pay_period_id: null, check_number: '04120', previous_check_numbers: [],
      payee: 'Treasurer of Guam', amount: '412.40', register_date: '2026-12-15', status: 'issued', reconciliation_status: 'outstanding',
      issue_state: 'issued', issue_state_on: '2026-12-15', issued_on: '2026-12-15', issued_by: 'Demo Admin', issuance_method: 'payment_confirmation',
      issuance_reference: null, issued_outside_app: false, latest_reconciliation_event: null },
  ],
  // As CheckRegisterService returns it: amounts are decimal strings, by_status covers every status.
  summary: { count: 2, amount: '496.9', active_amount: '496.9', voided_count: 0, reconciled_count: 0, outstanding_count: 2, action_required_count: 0,
    by_status: {
      unprepared: { count: 0, amount: '0.0' }, prepared: { count: 1, amount: '84.5' }, issued: { count: 1, amount: '412.4' },
      cleared: { count: 0, amount: '0.0' }, replacement_required: { count: 0, amount: '0.0' }, voided: { count: 0, amount: '0.0' },
      not_reconcilable: { count: 0, amount: '0.0' },
    } },
  pagination: { page: 1, per_page: 25, total_count: 2, total_pages: 1, next_page: null },
};
const obligation = { entry_ids: [1], firm_date_from_draft_drt: false };
const liabilities = {
  company_id: 1, as_of: '2026-12-18',
  totals: { calculated_amount: 1037.4, prepared_amount: 412.4, paid_amount: 412.4, outstanding_amount: 625, unreserved_amount: 625, overdue_count: 1 },
  obligations: [
    // A prior-year payroll still unpaid: it shows whatever the date range.
    { ...obligation, key: 'drt-2025-12', pay_period_id: 2, authority: 'Guam Department of Revenue and Taxation', liability_date: '2025-12-20',
      period_start: '2025-12-01', period_end: '2025-12-15', pay_date: '2025-12-20', due_date: '2026-01-15',
      calculated_amount: 625, prepared_amount: 0, paid_amount: 0, outstanding_amount: 625, unreserved_amount: 625, status: 'overdue', payments: [],
      categories: [{ category: 'guam_income_tax_withheld', amount: 625 }] },
    { ...obligation, key: 'drt-2026-11', pay_period_id: 5, authority: 'Guam Department of Revenue and Taxation', liability_date: '2026-12-05',
      period_start: '2026-11-16', period_end: '2026-11-30', pay_date: '2026-12-05', due_date: '2027-01-15',
      calculated_amount: 412.4, prepared_amount: 412.4, paid_amount: 412.4, outstanding_amount: 0, unreserved_amount: 0, status: 'paid',
      categories: [{ category: 'guam_income_tax_withheld', amount: 412.4 }],
      payments: [{ id: 61, payable_to: 'Treasurer of Guam', check_number: '04120', payment_method: 'check', payment_date: '2026-12-15',
        paid_at: '2026-12-15T02:00:00Z', status: 'paid', amount: 412.4 }] },
  ],
  payments: [],
};

async function mockApi(page: Page) {
  const listRequests: URLSearchParams[] = [];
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
    if (path.endsWith('/non_employee_checks/next_check_number')) return route.fulfill({ json: { suggested_check_number: '4122', next_check_number: 4122 } });
    if (path.endsWith('/non_employee_checks')) {
      listRequests.push(url.searchParams);
      const q = (url.searchParams.get('q') ?? '').toLowerCase();
      const rows = payments.filter((row) => !q || row.payable_to.toLowerCase().includes(q));
      return route.fulfill({ json: { non_employee_checks: rows,
        summary: { count: q ? rows.length : 26, active_count: q ? rows.length : 26, active_amount: q ? rows.reduce((sum, row) => sum + row.amount, 0) : 8412.37 },
        pagination: { page: 1, per_page: 25, total_count: q ? rows.length : 26, total_pages: q ? 1 : 2, next_page: q ? null : 2 } } });
    }
    const one = path.match(/\/non_employee_checks\/(\d+)$/);
    if (one) {
      const found = [...payments, older].find((row) => row.id === Number(one[1]));
      return found ? route.fulfill({ json: { non_employee_check: found } }) : route.fulfill({ status: 404, json: { error: 'Not found' } });
    }
    if (path.endsWith('/history')) return route.fulfill({ json: { history: [] } });
    if (path.endsWith('/check_register')) return route.fulfill({ json: { check_register: register } });
    if (path.includes('/remittance_recording')) return route.fulfill({ status: 404, json: { error: 'Not enabled' } });
    if (path.endsWith('/payroll_liability_center')) return route.fulfill({ json: { payroll_liability_center: liabilities } });
    return route.fulfill({ json: {} });
  });
  return listRequests;
}

// On a computer every filter is on screen. On a phone the search and export
// are, and the rest wait behind one Filter button; nothing sits off screen.
async function expectFiltersFit(page: Page, label: string) {
  const row = page.getByRole('group', { name: label });
  const width = page.viewportSize()?.width ?? 0;
  const filter = row.getByRole('button', { name: 'Filter', exact: true });
  await expect(row.getByRole('searchbox')).toBeVisible();
  if (width < 1024) {
    await expect(row.getByRole('combobox')).toHaveCount(0);
    await filter.click();
    await expect(filter).toHaveAttribute('aria-expanded', 'true');
  } else await expect(filter).toBeHidden();
  const controls = row.locator('input, select, button').filter({ visible: true });
  const count = await controls.count();
  expect(count).toBeGreaterThan(3);
  const rowBox = (await row.boundingBox())!;
  for (let index = 0; index < count; index += 1) {
    const box = (await controls.nth(index).boundingBox())!;
    expect(box.x + box.width, `control ${index} inside the filter row`).toBeLessThanOrEqual(rowBox.x + rowBox.width + 1);
    expect(box.x + box.width, `control ${index} on screen`).toBeLessThanOrEqual(width);
  }
  if (width < 1024) await filter.click();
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

    test('three tabs, each in the URL, newest payments first with the server total', async ({ page }) => {
      const listRequests = await mockApi(page);
      await page.goto('/checks-payments');
      await expect(page.getByRole('tab', { name: 'Payments' })).toHaveAttribute('aria-selected', 'true');
      await expect(page.getByText(/26 payments · \$8,412\.37 total/)).toBeVisible();
      await expect(page.getByText('Page 1 of 2')).toBeVisible();
      expect(listRequests.at(-1)?.get('page')).toBe('1');
      await expectFiltersFit(page, 'Filter payments');
      await shot(page, 'tab-payments');

      const paid = page.locator('[data-payment-id="61"]');
      await paid.getByRole('button', { name: 'Details' }).click();
      await expect(paid.getByText('Demo Admin, ', { exact: false }).first()).toBeVisible();
      await expect(paid.getByText('Harbor Finch Demo (Client)')).toBeVisible();
      await expect(paid.getByText(/by Demo Admin$/)).toBeVisible();
      await paid.scrollIntoViewIfNeeded();
      await shot(page, 'expanded-row');

      await page.getByRole('tab', { name: 'Taxes owed' }).click();
      await expect(page).toHaveURL(/tab=taxes-owed/);
      // The prior-year payroll is still owed, whatever the paid-history range.
      await expect(page.getByText('Payday Dec 20, 2025').first()).toBeVisible();
      await shot(page, 'tab-taxes-owed');

      await page.getByRole('tab', { name: 'Check register' }).click();
      await expect(page).toHaveURL(/tab=register/);
      await expect(page.getByText(/Printed .* · not issued yet/)).toBeVisible();
      await expectFiltersFit(page, 'Filter the register');
      await shot(page, 'tab-register');
    });

    test('a link to an older payment opens it expanded above the list', async ({ page }) => {
      await mockApi(page);
      await page.goto('/checks-payments?tab=payments&payment=64');
      const pinned = page.getByRole('region', { name: 'Payment from a link' });
      await expect(pinned).toBeVisible();
      await expect(pinned.getByText(/isn’t on this page of the list/)).toBeVisible();
      await expect(pinned.getByText(/staff member not recorded/)).toBeVisible();
      await expect(pinned.getByText('Payer not recorded')).toBeVisible();
      await shot(page, 'deep-link');
    });
  });
}
