import { expect, test, type Locator, type Page } from '@playwright/test';
import { choosePaymentType, paymentAction } from './helpers/payment-rows';

// Payments & check register for a busy client, against a mocked API with
// made-up records and round numbers. Set EVIDENCE_DIR to save a picture of
// each page; with EVIDENCE_BEFORE=1 only the pictures are taken, so the same
// file can photograph an older version of the pages.
const evidenceDir = process.env.EVIDENCE_DIR;
const before = process.env.EVIDENCE_BEFORE === '1';
const DRT = 'Guam Department of Revenue and Taxation';
const TREASURY = 'United States Treasury';

const base = {
  company_id: 1, line_items: [], voided: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  version: '2026-12-01T00:00:00.000000Z', payment_method: 'check', print_count: 0, edit_count: 0, created_by_name: 'Demo Admin',
  issued_outside_app: false, pay_period_id: null, payment_period_type: 'none',
};
const printed = { check_status: 'printed', list_status: 'printed', printed_at: '2026-12-22T01:00:00Z', print_count: 1, printed_by_name: 'Demo Admin' };
const paid = { ...printed, check_status: 'paid', list_status: 'paid', paid_at: '2026-12-23T02:00:00Z', paid_by_name: 'Demo Admin' };
const payPeriod = { id: 5, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31' };
const payments = [
  { ...base, ...paid, id: 61, pay_period_id: 5, check_number: '4120', payable_to: 'Treasurer of Guam', amount: 120000, check_type: 'tax_deposit',
    payment_period_type: 'pay_period', liability_payment: true, liability_allocated_amount: 120000, payment_date: '2026-12-31', pay_period: payPeriod },
  { ...base, ...printed, id: 62, check_number: '4121', payable_to: 'Island Freight Demo', amount: 800, check_type: 'vendor', payment_date: '2026-12-22', memo: 'December freight' },
  { ...base, id: 63, check_number: null, payable_to: 'Coral Office Supply Demo', amount: 40, check_type: 'vendor', payment_date: '2026-12-20', check_status: 'pending', list_status: 'draft' },
  { ...base, id: 64, check_number: '4122', payable_to: 'Harbor Supply Demo', amount: 300, check_type: 'vendor', payment_date: '2026-12-19', check_status: 'unprinted', list_status: 'draft' },
];
const registerRow = {
  source_type: 'non_employee_check', pay_period_id: null, previous_check_numbers: [], issued_outside_app: false, latest_reconciliation_event: null,
  issuance_reference: null, reconciliation_status: 'outstanding', check_type: 'vendor',
};
const registerRows = [
  { ...registerRow, source_id: 61, check_number: '4120', payee: 'Treasurer of Guam', check_type: 'tax_deposit', amount: '120000.00', register_date: '2026-12-31', status: 'issued',
    issue_state: 'issued', issue_state_on: '2026-12-31', issued_on: '2026-12-31', issued_by: 'Demo Admin', issuance_method: 'payment_confirmation' },
  { ...registerRow, source_id: 62, check_number: '4121', payee: 'Island Freight Demo', amount: '800.00', register_date: '2026-12-22', status: 'prepared',
    issue_state: 'printed', issue_state_on: '2026-12-22', issued_on: null, issued_by: null, issuance_method: null },
  { ...registerRow, source_id: 60, check_number: '3987', payee: 'Old Banyan Repairs Demo', amount: '450.00', register_date: '2026-03-12', status: 'issued',
    issue_state: 'issued', issue_state_on: '2026-03-12', issued_on: '2026-03-12', issued_by: 'Demo Admin', issuance_method: 'payment_confirmation' },
];
const obligation = (key: number, authority: string, amount: number, extra: object = {}) => ({
  entry_ids: [key], firm_date_from_draft_drt: false, key: `${key}-${authority}`, pay_period_id: key, authority,
  calculated_amount: amount, prepared_amount: 0, paid_amount: 0, outstanding_amount: amount, unreserved_amount: amount, status: 'unpaid', due_date: null, payments: [],
  categories: authority === DRT ? [{ category: 'guam_income_tax_withheld', amount }]
    : [{ category: 'social_security_employee', amount: amount / 2 }, { category: 'social_security_employer', amount: amount / 2 }], ...extra,
});
const first = { period_start: '2026-12-14', period_end: '2026-12-27', pay_date: '2026-12-31', liability_date: '2026-12-31' };
const second = { period_start: '2026-11-30', period_end: '2026-12-13', pay_date: '2026-12-17', liability_date: '2026-12-17' };
const liabilities = {
  company_id: 1, as_of: '2027-01-02', remittance_estimates_enabled: false, remittance_recording_enabled: false,
  totals: { calculated_amount: 600000, prepared_amount: 0, paid_amount: 0, outstanding_amount: 600000, unreserved_amount: 600000, overdue_count: 1 },
  obligations: [
    obligation(5, DRT, 200000, first), obligation(4, DRT, 100000, { ...second, due_date: '2026-12-28', status: 'overdue' }),
    obligation(5, TREASURY, 200000, first), obligation(4, TREASURY, 100000, second),
  ],
  payments: [],
};

const catchUpRow = {
  assumed_date: '2027-01-02', original_date: '2026-12-31', original_year: 2026, year_change: true, date_conflict: true, tax_year_1099: null, collisions: [],
  before: { check_type: 'tax_deposit', payable_to: 'Treasurer of Guam', check_number: '4410', amount: '200000.00', created_at: '2027-01-02T00:00:00Z', printed_at: null },
};

async function mockApi(page: Page, { viewOnly = false, firmAdmin = false, recordingFails = false }: { viewOnly?: boolean; firmAdmin?: boolean; recordingFails?: boolean } = {}) {
  let recordingBroken = recordingFails;
  const registerRequests: URLSearchParams[] = [];
  await page.clock.setFixedTime(new Date('2027-01-02T00:00:00Z'));
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname;
    if (firmAdmin && request.method() === 'POST' && path.endsWith('/non_employee_checks')) {
      const sent = request.postDataJSON().non_employee_check;
      expect(sent).toMatchObject({ amount: 200000, pay_period_id: 5, liability_entry_ids: [5], payment_method: 'check', check_number: '4410' });
      return route.fulfill({ status: 201, json: { non_employee_check: { ...base, ...sent, id: 90, check_status: 'unprinted', list_status: 'draft', liability_payment: true } } });
    }
    if (firmAdmin && path.endsWith('/check_catch_ups/preview')) return route.fulfill({ status: 201, json: { id: 20, cutoff: '2027-01-02', rows: [
      { ...catchUpRow, id: 64, before: { ...catchUpRow.before, check_number: '4122', payable_to: 'Harbor Supply Demo', amount: '300.00', check_type: 'vendor' } },
      { ...catchUpRow, id: 90, link: 'existing', pay_period_id: 5, end_date: '2026-12-27' },
    ] } });
    if (path.endsWith('/check_catch_ups')) return route.fulfill({ json: { check_catch_ups: [] } });
    if (request.method() !== 'GET') return route.fulfill({ status: 405, json: { error: 'Read only' } });
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Demo Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['payroll_operations', 'use_printer_profiles', ...(firmAdmin ? ['catch_up_checks'] : [])],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: {
      companies: [{ id: 1, name: 'Harbor Finch Demo', organization_id: 1, active: true, client_capabilities: [], ...(viewOnly ? { workspace_can_write: false } : {}) }],
      can_switch_company: false, current_company_id: 1,
    } });
    if (path.endsWith('/non_employee_checks/next_check_number')) return route.fulfill({ json: { suggested_check_number: '4123', next_check_number: 4123 } });
    if (path.endsWith('/non_employee_checks')) return route.fulfill({ json: { non_employee_checks: payments,
      summary: { count: 4, active_count: 4, active_amount: 121140 },
      pagination: { page: 1, per_page: 25, total_count: 4, total_pages: 1, next_page: null } } });
    if (path.endsWith('/history')) return route.fulfill({ json: { history: [] } });
    if (path.endsWith('/check_register')) {
      registerRequests.push(url.searchParams);
      const [from, status] = [url.searchParams.get('from') || '', url.searchParams.get('status')];
      const rows = url.searchParams.get('q') === 'Nobody' ? [] : registerRows.filter((row) => row.register_date >= from && (!status || row.status === status));
      const total = rows.reduce((sum, row) => sum + Number(row.amount), 0).toFixed(1);
      const none = { count: 0, amount: '0.0' };
      return route.fulfill({ json: { check_register: { from: url.searchParams.get('from'), to: url.searchParams.get('to'), rows,
        summary: { count: rows.length, amount: total, active_amount: total, voided_count: 0, reconciled_count: 0, outstanding_count: rows.length, action_required_count: 0,
          by_status: { unprepared: none, prepared: none, issued: { ...none, count: rows.filter((row) => row.status === 'issued').length }, cleared: none, replacement_required: none, voided: none, not_reconcilable: none } },
        pagination: { page: 1, per_page: 25, total_count: rows.length, total_pages: 1, next_page: null } } } });
    }
    if (recordingFails && path.endsWith('/remittance_recording')) {
      if (recordingBroken) {
        recordingBroken = false;
        return route.fulfill({ status: 500, json: { error: 'The server had a problem.' } });
      }
      // The older payday is on the second page of payrolls.
      const second = url.searchParams.get('page') === '2';
      return route.fulfill({ json: { withdraw_only: false, next_page: second ? null : 2, reservations: [], settlements: [],
        periods: [second ? { id: 4, start_date: '2026-11-30', end_date: '2026-12-13', delivered_on: null } : { id: 5, start_date: '2026-12-14', end_date: '2026-12-27', delivered_on: null }] } });
    }
    if (path.includes('/remittance_recording')) return route.fulfill({ status: 404, json: { error: 'Not enabled' } });
    if (path.endsWith('/payroll_liability_center')) return route.fulfill({ json: { payroll_liability_center: { ...liabilities, remittance_recording_enabled: recordingFails } } });
    if (path.endsWith('/check_payees')) return route.fulfill({ json: { check_payees: [], can_manage: true } });
    if (path.endsWith('/check_payment_templates')) return route.fulfill({ json: { check_payment_templates: [], memo_placeholders: [], can_manage: true } });
    return route.fulfill({ json: {} });
  });
  return registerRequests;
}

async function shot(page: Page, name: string, fullPage = false) {
  const width = page.viewportSize()?.width ?? 0;
  if (!before) {
    const sideways = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    expect(sideways, 'no sideways scrolling').toBeLessThanOrEqual(1);
  }
  if (evidenceDir) await page.screenshot({ path: `${evidenceDir}/${name}-${width}.png`, animations: 'disabled', fullPage });
}

/** Dollar amounts on the page that are drawn on more than one line. */
const brokenAmounts = (page: Page) => page.evaluate(() => {
  const walker = document.createTreeWalker(document.querySelector('[role="tabpanel"]')!, NodeFilter.SHOW_TEXT);
  const broken: string[] = [];
  let seen = 0;
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    for (const match of (node.textContent ?? '').matchAll(/\$[\d,]+\.\d{2}/g)) {
      const range = document.createRange();
      range.setStart(node, match.index);
      range.setEnd(node, match.index + match[0].length);
      const lines = new Set(Array.from(range.getClientRects()).filter((box) => box.width > 0).map((box) => Math.round(box.top)));
      if (lines.size > 0) seen += 1;
      if (lines.size > 1) broken.push(match[0]);
    }
  }
  return { seen, broken };
});

const onScreen = async (page: Page, locator: Locator) => {
  const box = (await locator.boundingBox())!;
  const size = page.viewportSize()!;
  expect(box.x).toBeGreaterThanOrEqual(0);
  expect(box.y).toBeGreaterThanOrEqual(0);
  expect(box.x + box.width).toBeLessThanOrEqual(size.width);
  expect(box.y + box.height).toBeLessThanOrEqual(size.height);
};

for (const viewport of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('pictures of the four pages', async ({ page }) => {
      await mockApi(page);
      await page.goto('/checks-payments');
      await expect(page.getByText('Harbor Supply Demo', { exact: true })).toBeVisible();
      await shot(page, 'payments');
      await shot(page, 'payments-full', true);
      await page.getByRole('button', { name: /^New payment$/i }).click();
      await expect(page.getByRole('textbox', { name: 'Check number' })).toHaveValue('4123');
      await shot(page, 'new-payment');
      await shot(page, 'new-payment-full', true);
      await page.goto('/checks-payments?tab=register');
      await expect(page.getByText('Island Freight Demo')).toBeVisible();
      await shot(page, 'check-register');
      await shot(page, 'check-register-full', true);
      await page.goto('/checks-payments?tab=taxes-owed');
      await expect(page.getByText('Payday Dec 31, 2026').first()).toBeVisible();
      await shot(page, 'taxes-owed');
      await shot(page, 'taxes-owed-full', true);
      await page.getByText('Payday Dec 31, 2026').first().evaluate((element) => element.closest('section')!.scrollIntoView({ block: 'center' }));
      await shot(page, 'taxes-owed-rows');
    });

    test('Taxes owed keeps six-figure amounts on one line and lists what a combined payment covers', async ({ page }) => {
      test.skip(before, 'pictures only');
      await mockApi(page);
      await page.goto('/checks-payments?tab=taxes-owed');
      await expect(page.getByText('Payday Dec 31, 2026').first()).toBeVisible();
      const amounts = await brokenAmounts(page);
      expect(amounts.seen).toBeGreaterThan(15);
      expect(amounts.broken).toEqual([]);

      await page.getByRole('button', { name: 'Prepare combined $300,000.00 payment' }).first().click();
      const dialog = page.getByRole('dialog', { name: 'One payment for 2 paydays' });
      await expect(dialog.getByRole('listitem')).toHaveCount(2);
      await expect(dialog.getByText('$300,000.00')).toBeVisible();
      await onScreen(page, dialog.getByRole('button', { name: 'Continue to the payment' }));
      await shot(page, 'combined-payment');
      await dialog.getByRole('button', { name: 'Continue to the payment' }).click();
      await expect(page.getByText('Pays the taxes owed for 2 paydays')).toBeVisible();
      await expect(page.getByRole('combobox', { name: 'What is this payment for?' })).toHaveValue('tax_deposit');
      // The bar sits at the bottom of the screen once the page stops moving.
      const bar = page.getByRole('button', { name: 'Prepare payment' });
      await expect.poll(async () => { const box = (await bar.boundingBox())!; return viewport.height - box.y - box.height; }).toBeLessThan(40);
      await page.waitForTimeout(600);
      await shot(page, 'combined-payment-form');
    });

    test('a new payment keeps Create payment in view and points at what is missing', async ({ page }) => {
      test.skip(before, 'pictures only');
      await mockApi(page);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      const create = page.getByRole('button', { name: 'Create payment' });
      await expect(create).toBeInViewport({ ratio: 1 });
      // Under nothing else on a phone: a press lands on it.
      expect(await create.evaluate((button) => {
        const box = button.getBoundingClientRect();
        return button.contains(document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2));
      })).toBe(true);
      await page.getByText(/^More details/).click();
      await page.getByRole('textbox', { name: 'Reference number' }).scrollIntoViewIfNeeded();
      await expect(create).toBeInViewport({ ratio: 1 });
      await create.click();
      await expect(page.getByRole('combobox', { name: 'What is this payment for?' })).toBeFocused();
      await expect(page.getByText('Choose what this payment is for.')).toBeInViewport();
      await shot(page, 'new-payment-missing');
      await choosePaymentType(page, 'vendor');
      await expect(page.getByText('Choose what this payment is for.')).toHaveCount(0);
    });

    test('a payment row shows one main action, and its menu stays on screen on the last row', async ({ page }) => {
      test.skip(before, 'pictures only');
      await mockApi(page);
      await page.goto('/checks-payments');
      const last = page.locator('[data-payment-id="64"]');
      await expect(last.getByRole('button')).toHaveCount(3);
      await last.scrollIntoViewIfNeeded();
      await paymentAction(last, 'Void');
      const menu = last.getByRole('menu');
      await expect(menu).toBeVisible();
      await onScreen(page, menu);
      await shot(page, 'row-more-menu');
      await page.keyboard.press('Escape');
      await expect(last.getByRole('button', { name: /^More actions/ })).toBeFocused();

      await (await paymentAction(page.locator('[data-payment-id="61"]'), 'Edit memo and notes')).click();
      await expect(page.getByText(/^Paid\. Void it to change the amount\./)).toBeVisible();
      await shot(page, 'paid-payment-edit');
    });

    test('filters say how many are set, and the register covers 90 days until a number or all dates', async ({ page }) => {
      test.skip(before, 'pictures only');
      const requests = await mockApi(page);
      await page.goto('/checks-payments?tab=register');
      await expect(page.getByText('Checks dated from Oct 4, 2026 through Jan 2, 2027')).toBeVisible();
      expect(requests.at(-1)?.get('from')).toBe('2026-10-04');
      const row = page.getByRole('group', { name: 'Filter the register' });
      if (viewport.width < 1024) {
        await row.getByRole('button', { name: 'Filter', exact: true }).click();
        await row.getByRole('combobox', { name: 'Payment status' }).selectOption('issued');
        await expect(row.getByRole('button', { name: 'Filter · 1 set' })).toBeVisible();
        await shot(page, 'register-filters-open');
      } else {
        await expect(row.getByRole('combobox', { name: 'Payment status' })).toBeVisible();
      }
      const search = row.getByRole('searchbox');
      await search.fill('4120');
      await expect.poll(() => requests.at(-1)?.get('from')).toBe('1900-01-01');
      await expect(page.getByText('Checks on any date', { exact: true })).toBeVisible();
      await search.fill('Nobody');
      await page.getByRole('button', { name: 'Search all dates' }).click();
      await expect.poll(() => requests.at(-1)?.get('q') === 'Nobody' && requests.at(-1)?.get('from')).toBe('1900-01-01');
    });

    test('the register finds every outstanding check, however old, in one press', async ({ page }) => {
      test.skip(before, 'pictures only');
      const requests = await mockApi(page);
      await page.goto('/checks-payments?tab=register');
      await expect(page.getByText('Island Freight Demo')).toBeVisible();
      await expect(page.getByText('Old Banyan Repairs Demo')).toBeHidden();
      const button = page.getByRole('button', { name: 'Outstanding checks, any date' });
      await button.click();
      await expect(button).toHaveAttribute('aria-pressed', 'true');
      await expect.poll(() => requests.at(-1)?.get('status')).toBe('issued');
      expect(requests.at(-1)?.get('from')).toBe('1900-01-01');
      await expect(page.getByText('Checks on any date', { exact: true })).toBeVisible();
      await expect(page.getByText('Old Banyan Repairs Demo')).toBeVisible();
      await expect(page.getByText('Island Freight Demo')).toBeHidden();
      await shot(page, 'outstanding-any-date');
    });

    test('a check already handed over goes from Taxes owed to Catch up past payments', async ({ page }) => {
      test.skip(before, 'pictures only');
      await mockApi(page, { firmAdmin: true });
      await page.goto('/checks-payments?tab=taxes-owed');
      await page.getByRole('button', { name: 'Already paid this?' }).first().click();
      await expect(page.getByText(/Catch up past payments opens with this check ready to pick/)).toBeVisible();
      await page.getByRole('textbox', { name: 'Check number' }).fill('4410');
      await page.getByLabel('Payment date').fill('2026-12-31');
      await page.evaluate(() => document.querySelector('main')?.scrollTo(0, 0));
      await shot(page, 'already-paid-check');
      await page.getByRole('button', { name: 'Save and continue' }).click();
      await expect(page).toHaveURL(/\/checks-payments\/catch-up\?payment=90&company=1$/);
      await expect(page.getByText(/^Your check is saved\./)).toBeVisible();
      await shot(page, 'catch-up-start');
      await page.getByRole('button', { name: 'Build preview' }).click();
      const picked = page.getByRole('checkbox', { name: 'Select #4410' });
      await expect(picked).toBeChecked();
      await expect(page.getByRole('checkbox', { name: 'Select #4122' })).not.toBeChecked();
      await expect(page.getByLabel('Paid date for #4410')).toHaveValue('2026-12-31');
      await expect(page.getByText('1 of 2 selected · $200,000.00')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Save selection' })).toBeEnabled();
      await shot(page, 'catch-up-picked');
    });

    test('recorded payments that don’t load can be tried again, and an older payday opens its own record', async ({ page }) => {
      test.skip(before, 'pictures only');
      await mockApi(page, { recordingFails: true });
      await page.goto('/checks-payments?tab=taxes-owed');
      const alert = page.getByRole('alert').filter({ hasText: 'couldn’t be loaded' });
      await expect(alert).toBeVisible();
      await expect(page.getByRole('button', { name: 'Already paid this?' })).toHaveCount(0);
      await shot(page, 'recording-not-loaded');
      await alert.getByRole('button', { name: 'Try again' }).click();
      await expect(alert).toHaveCount(0);
      await page.getByRole('button', { name: 'Already paid this?' }).nth(1).click();
      const dialog = page.getByRole('dialog', { name: 'Record payment' });
      await expect(dialog).toBeVisible();
      await expect(dialog.getByText('Nov 30 – Dec 13, 2026').first()).toBeVisible();
    });

    test('a view-only person sees no action they can’t use', async ({ page }) => {
      test.skip(before, 'pictures only');
      await mockApi(page, { viewOnly: true });
      await page.goto('/checks-payments');
      const row = page.locator('[data-payment-id="62"]');
      await paymentAction(row, 'Voucher');
      await expect(row.getByRole('menuitem')).toHaveCount(1);
      await expect(page.getByRole('button', { name: 'New payment' })).toHaveCount(0);
      await page.goto('/checks-payments?tab=register');
      await expect(page.getByText('Island Freight Demo')).toBeVisible();
      await expect(page.getByRole('button', { name: /Mark cleared|Needs replacement|Lost check/ })).toHaveCount(0);
      await page.goto('/checks-payments?tab=taxes-owed');
      await expect(page.getByText('Payday Dec 31, 2026').first()).toBeVisible();
      await expect(page.getByRole('button', { name: /Prepare|Already paid|Save/ })).toHaveCount(0);
      await expect(page.getByLabel(/^Due date for/)).toHaveCount(0);
      await shot(page, 'taxes-owed-view-only');
    });
  });
}
