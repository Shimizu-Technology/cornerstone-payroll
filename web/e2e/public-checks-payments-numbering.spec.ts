import { readFileSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import { twoPagePdf } from './fixtures/synthetic-pdf';
import { choosePaymentType, paymentAction } from './helpers/payment-rows';

// Checks & payments numbering and confirmations, against a mocked API with
// made-up records. Set EVIDENCE_DIR to also save the screenshots.
const evidenceDir = process.env.EVIDENCE_DIR;
// For evidence, HISTORICAL_CHECK_PDF names a PDF the API rendered for a made-up
// caught-up check; otherwise a synthetic PDF stands in.
const historicalCheckPdf = process.env.HISTORICAL_CHECK_PDF;

const base = {
  company_id: 1, line_items: [], voided: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  version: '2026-12-01T00:00:00.000000Z',
  payment_method: 'check', print_count: 0, edit_count: 0, created_by_name: 'Review Admin',
};
const grtNovember = {
  ...base, id: 31, pay_period_id: null, check_number: '03145', payable_to: 'Treasurer of Guam', amount: 3156.77,
  check_type: 'grt', payment_period_type: 'month', tax_year: 2026, tax_month: 11, payment_date: '2026-12-18',
  check_status: 'printed', printed_at: '2026-12-18T01:00:00Z',
};
const draft = {
  ...base, id: 32, pay_period_id: null, check_number: null, payable_to: 'Harbor Finch Supply', amount: 84.5,
  check_type: 'vendor', payment_period_type: 'none', payment_date: '2026-12-18', check_status: 'pending',
};
const register = {
  from: '2026-01-01', to: '2026-12-18',
  rows: [
    { source_type: 'non_employee_check', source_id: 31, pay_period_id: null, check_number: '03145', previous_check_numbers: [],
      payee: 'Treasurer of Guam', amount: '3156.77', register_date: '2026-12-18', status: 'prepared', reconciliation_status: 'outstanding',
      issue_state: 'printed', issue_state_on: '2026-12-18', issued_on: null, issued_by: null, issuance_method: 'payment_confirmation',
      issuance_reference: null, latest_reconciliation_event: null },
    { source_type: 'non_employee_check', source_id: 33, pay_period_id: null, check_number: '03146', previous_check_numbers: [],
      payee: 'Harbor Finch Supply', amount: '42.00', register_date: '2026-12-19', status: 'unprepared', reconciliation_status: 'outstanding',
      issue_state: 'planned', issue_state_on: '2026-12-19', issued_on: null, issued_by: null, issuance_method: 'payment_confirmation',
      issuance_reference: null, latest_reconciliation_event: null },
  ],
  summary: { count: 2, amount: '3198.77', reconciled_count: 0, outstanding_count: 2, action_required_count: 0, by_status: {} },
};
const liabilities = {
  company_id: 1, as_of: '2026-12-18',
  remittance_estimates_enabled: false, remittance_recording_enabled: false,
  totals: { calculated_amount: 412.4, prepared_amount: 0, paid_amount: 0, outstanding_amount: 412.4, unreserved_amount: 412.4, overdue_count: 0 },
  obligations: [{
    key: 'drt-1', pay_period_id: 5, authority: 'Guam Department of Revenue and Taxation', liability_date: '2026-12-05',
    period_start: '2026-11-16', period_end: '2026-11-30', pay_date: '2026-12-05', due_date: '2027-01-15',
    calculated_amount: 412.4, prepared_amount: 0, paid_amount: 0, outstanding_amount: 412.4, unreserved_amount: 412.4,
    status: 'unpaid', entry_ids: [1], categories: [{ category: 'guam_income_tax_withheld', amount: 412.4 }],
  }],
  payments: [],
};

// wait holds the answer back, as a slow server would.
type CreateReply = { status: number; json: unknown; wait?: Promise<void> };

// Mark Printed requests and edits, as sent.
const markPrinted: unknown[] = [];
const edits: unknown[] = [];

// The list after a refusal: what someone else saved meanwhile.
async function mockApi(page: Page, createReplies: CreateReply[], listed: unknown[] = [draft, grtNovember], reloaded?: unknown[]) {
  const creates: unknown[] = [];
  markPrinted.length = 0;
  edits.length = 0;
  let refused = false;
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Review Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['payroll_operations', 'use_printer_profiles'],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Harbor Finch Demo', active: true, client_capabilities: ['manage_client_check_settings'] }], can_switch_company: false, current_company_id: 1 } });
    if (path.endsWith('/non_employee_checks/next_check_number')) return route.fulfill({ json: { suggested_check_number: '3147', next_check_number: 3146 } });
    if (path.endsWith('/non_employee_checks') && request.method() === 'POST') {
      creates.push(request.postDataJSON());
      const reply = createReplies.shift() ?? { status: 201, json: { non_employee_check: { ...draft, id: 40 } } };
      if (reply.wait) await reply.wait;
      return route.fulfill({ status: reply.status, json: reply.json });
    }
    if (path.endsWith('/non_employee_checks')) {
      const rows = refused && reloaded ? reloaded : listed;
      return route.fulfill({ json: { non_employee_checks: rows,
        summary: { count: rows.length, active_count: rows.length, active_amount: (rows as { amount: number }[]).reduce((sum, row) => sum + row.amount, 0) },
        pagination: { page: 1, per_page: 25, total_count: rows.length, total_pages: 1 } } });
    }
    const one = path.match(/\/non_employee_checks\/(\d+)$/);
    if (one && request.method() === 'GET') {
      const found = [...listed, grtNovember, draft].find((row) => (row as { id: number }).id === Number(one[1]));
      return found ? route.fulfill({ json: { non_employee_check: found } }) : route.fulfill({ status: 404, json: { error: 'Not found' } });
    }
    if (path.endsWith('/mark_printed') && request.method() === 'POST') {
      markPrinted.push(request.postDataJSON());
      refused = true;
      return route.fulfill({ status: 409, json: { code: 'check_changed',
        error: 'Check #2900 (now #2901) changed after you reviewed it. Nothing was done.',
        changed: [{ id: 35, shown_number: '2900', current_number: '2901' }] } });
    }
    if (/\/non_employee_checks\/\d+$/.test(path) && request.method() === 'PATCH') {
      edits.push(request.postDataJSON());
      refused = true;
      const current = (reloaded ?? listed)[0] as { id: number; check_number: string | null };
      return route.fulfill({ status: 409, json: { code: 'check_changed',
        error: 'Check #2400 (now #2401) changed after you reviewed it. Nothing was done.',
        changed: [{ id: current.id, shown_number: '2400', current_number: current.check_number }], non_employee_check: current } });
    }
    if (path.endsWith('/check_pdf')) return route.fulfill({ contentType: 'application/pdf', body: historicalCheckPdf ? readFileSync(historicalCheckPdf) : twoPagePdf() });
    if (path.endsWith('/check_register')) return route.fulfill({ json: { check_register: register } });
    if (path.includes('/remittance_recording')) return route.fulfill({ status: 404, json: { error: 'Not enabled' } });
    if (path.endsWith('/payroll_liability_center')) return route.fulfill({ json: { payroll_liability_center: liabilities } });
    return route.fulfill({ json: {} });
  });
  return creates;
}

async function shot(page: Page, name: string, { fullPage = false }: { fullPage?: boolean } = {}) {
  const width = page.viewportSize()?.width ?? 0;
  const sideways = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(sideways, 'no sideways scrolling').toBeLessThanOrEqual(1);
  if (evidenceDir) await page.screenshot({ path: `${evidenceDir}/${name}-${width}.png`, fullPage });
}

for (const viewport of [{ width: 1280, height: 900 }, { width: 390, height: 844 }]) {
  test.describe(`at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('new payment shows the suggested number, then a named conflict with a link', async ({ page }) => {
      const conflict = 'Check number 3147 is already used by the GRT check for November 2026 (#03145). Use a different number.';
      const creates = await mockApi(page, [{ status: 422, json: { code: 'check_number_conflict', error: conflict, conflict: {
        number: '3147', kind: 'payment', live: true, description: 'the GRT check for November 2026 (#03145)', message: conflict,
        link: { path: '/checks-payments?tab=payments&payment=31', label: 'Open that check' } } } }]);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      await choosePaymentType(page, 'grt');
      const number = page.getByRole('textbox', { name: 'Check number' });
      await expect(number).toHaveValue('3147');
      await number.scrollIntoViewIfNeeded();
      await expect(page.getByText('Suggested next check number.')).toBeVisible();
      await shot(page, 'suggested-number');

      await page.getByRole('textbox', { name: 'Payable to' }).fill('Treasurer of Guam');
      await page.getByPlaceholder('e.g., 256.78').fill('100');
      await page.getByRole('button', { name: 'Create payment' }).click();
      await expect(page.getByText(conflict)).toBeVisible();
      expect(creates[0]).toMatchObject({ suggested_check_number: '3147', non_employee_check: { check_number: '3147' } });
      await page.getByRole('link', { name: 'Open that check' }).scrollIntoViewIfNeeded();
      await shot(page, 'named-conflict');

      await page.getByRole('link', { name: 'Open that check' }).click();
      // The linked payment opens in the list, expanded.
      const linked = page.locator('[data-payment-id="31"]');
      await expect(linked).toHaveAttribute('data-linked-payment', 'true');
      await expect(linked.getByRole('button', { name: /Hide details/ })).toBeVisible();
      await shot(page, 'opened-from-link');
    });

    test('possible duplicate asks Open it / Create anyway with a reason', async ({ page }) => {
      const message = 'A GRT check for November 2026 for $3,156.77 already exists (#03145).';
      const creates = await mockApi(page, [{ status: 409, json: { code: 'possible_duplicate_payment', error: message, existing: {
        id: 31, check_number: '03145', description: 'GRT check for November 2026', amount: '3156.77',
        link: { path: '/checks-payments?payment=31', label: 'Open it' } }, duplicate_token: 'question-1' } }]);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      await choosePaymentType(page, 'grt');
      await page.getByRole('textbox', { name: 'Payable to' }).fill('Treasurer of Guam');
      await page.getByPlaceholder('e.g., 256.78').fill('3156.77');
      await page.getByRole('textbox', { name: 'Check number' }).fill('');
      await expect(page.getByRole('button', { name: 'Use #3147' })).toBeVisible();
      await page.getByRole('button', { name: 'Create payment' }).click();
      await expect(page.getByText(message)).toBeVisible();
      await page.getByLabel('Why create another one?').fill('DRT asked for an amended return payment');
      await page.getByRole('button', { name: 'Create anyway' }).scrollIntoViewIfNeeded();
      await shot(page, 'duplicate-warning');
      await page.getByRole('button', { name: 'Create anyway' }).click();
      await expect(page.getByText(/Draft check to Treasurer of Guam saved without a number/)).toBeVisible();
      expect(creates[1]).toMatchObject({ duplicate_override_reason: 'DRT asked for an amended return payment', duplicate_override_token: 'question-1',
        non_employee_check: { payable_to: 'Treasurer of Guam' } });
    });

    test('a duplicate answer about other matches asks again, listing every match', async ({ page }) => {
      const first = { id: 31, check_number: '03145', description: 'GRT check for November 2026', amount: '3156.77',
        link: { path: '/checks-payments?payment=31', label: 'Open it' } };
      const newer = { ...first, id: 34, check_number: '03148', link: { path: '/checks-payments?payment=34', label: 'Open it' } };
      const creates = await mockApi(page, [
        { status: 409, json: { code: 'possible_duplicate_payment', error: 'A GRT check for November 2026 for $3,156.77 already exists (#03145).',
          existing: first, matches: [first], duplicate_token: 'question-1' } },
        { status: 409, json: { code: 'possible_duplicate_payment', asked_again: true, existing: newer, matches: [newer, first], duplicate_token: 'question-2',
          error: 'The possible duplicates changed since you answered. Nothing was saved. A GRT check for November 2026 for $3,156.77 already exists (#03148). 1 more like it exists.' } },
      ]);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      await choosePaymentType(page, 'grt');
      await page.getByRole('textbox', { name: 'Payable to' }).fill('Treasurer of Guam');
      await page.getByPlaceholder('e.g., 256.78').fill('3156.77');
      await page.getByRole('textbox', { name: 'Check number' }).fill('');
      await page.getByRole('button', { name: 'Create payment' }).click();
      await page.getByLabel('Why create another one?').fill('DRT asked for an amended return payment');
      await page.getByRole('button', { name: 'Create anyway' }).click();

      await expect(page.getByText(/The possible duplicates changed since you answered/)).toBeVisible();
      expect(creates[1]).toMatchObject({ duplicate_override_token: 'question-1' });
      await expect(page.getByLabel('Why create another one?')).toHaveValue('');
      await expect(page.getByRole('link', { name: 'Open GRT check for November 2026 (#03145)' })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Create anyway' })).toBeDisabled();
      await page.getByRole('button', { name: 'Create anyway' }).scrollIntoViewIfNeeded();
      await shot(page, 'duplicate-asked-again');
      expect(creates).toHaveLength(2);
    });

    test('Mark Printed sends the number and saved version reviewed and names the change when the check changed', async ({ page }) => {
      const prepared = { ...grtNovember, id: 35, check_number: '2900', check_status: 'unprinted', printed_at: null,
        payable_to: 'Harbor Finch Supply', check_type: 'vendor', updated_at: '2026-12-10T01:02:03.456Z', version: '2026-12-10T01:02:03.456789Z' };
      await mockApi(page, [], [prepared], [{ ...prepared, check_number: '2901', version: '2026-12-10T01:05:00.000001Z' }]);
      await page.goto('/checks-payments');
      await (await paymentAction(page, 'Mark Printed')).click();

      const refused = page.getByText(/Check #2900 \(now #2901\) changed after you reviewed it, so nothing was marked printed/);
      await expect(refused).toBeVisible();
      expect(markPrinted).toEqual([{ expected_check_number: '2900', expected_version: '2026-12-10T01:02:03.456789Z' }]);
      // The reloaded list shows the number saved now.
      await expect(page.getByText(/Check #2901/).first()).toBeVisible();
      await refused.scrollIntoViewIfNeeded();
      await shot(page, 'mark-printed-changed');
    });

    test('an edit of a check renumbered since the form opened is refused, and the form shows the saved number', async ({ page }) => {
      const opened = { ...grtNovember, id: 39, check_number: '2400', check_status: 'unprinted', printed_at: null,
        payable_to: 'Harbor Finch Supply', check_type: 'vendor', memo: 'Supplies', version: '2026-12-10T01:02:03.456789Z' };
      const renumbered = { ...opened, check_number: '2401', version: '2026-12-10T01:05:00.000001Z' };
      await mockApi(page, [], [opened], [renumbered]);
      await page.goto('/checks-payments');
      await (await paymentAction(page, 'Edit')).click();
      const dialog = page.getByRole('dialog', { name: 'Edit payment' });
      await dialog.getByPlaceholder('e.g., May GRT payment').fill('Office supplies');
      await dialog.getByRole('button', { name: 'Save Changes' }).click();

      const refused = page.getByText(/Check #2400 \(now #2401\) changed after you reviewed it, so nothing was saved/);
      await expect(refused).toBeVisible();
      expect(edits).toHaveLength(1);
      expect(edits[0]).toMatchObject({ expected_check_number: '2400', expected_version: '2026-12-10T01:02:03.456789Z' });
      await expect(dialog.getByRole('textbox', { name: 'Check Number', exact: true })).toHaveValue('2401');
      await refused.scrollIntoViewIfNeeded();
      await shot(page, 'stale-edit-refused');
    });

    test('the pay run panel turns Print off while a check number is typed but not saved', async ({ page }) => {
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: `import { mountNonEmployeeChecksPanelHarness } from '/e2e/fixtures/non-employee-checks-panel-harness.tsx'; mountNonEmployeeChecksPanelHarness({});` });
      const print = page.getByRole('button', { name: 'Print', exact: true });
      await expect(print).toBeEnabled();
      await page.getByRole('textbox', { name: 'Check number for Harbor Finch Supply' }).fill('3141');
      await expect(print).toBeDisabled();
      await expect(print).toHaveAttribute('title', 'Save or discard the check-number changes before printing');
      await print.scrollIntoViewIfNeeded();
      await shot(page, 'print-off-unsaved-numbers', { fullPage: true });
    });

    test('delete asks in place; register says Printed and Planned; liability card says Payday', async ({ page }) => {
      await mockApi(page, []);
      await page.goto('/checks-payments?tab=taxes-owed');
      await expect(page.getByText('Payday Dec 5, 2026').first()).toBeAttached();
      await expect(page.getByText(/liability Dec/)).toHaveCount(0);
      await page.getByRole('tab', { name: 'Check register' }).click();
      await expect(page.getByText(/Printed .* · not issued yet/)).toBeVisible();
      await expect(page.getByText(/Planned .* · not issued yet/)).toBeVisible();
      await page.getByText(/Planned .* · not issued yet/).scrollIntoViewIfNeeded();
      await shot(page, 'register-planned-printed');

      await page.getByRole('tab', { name: 'Payments' }).click();

      await expect(page.getByText('Draft · no check number yet')).toBeVisible();
      await (await paymentAction(page, 'Delete the payment to Harbor Finch Supply')).click();
      const question = page.getByRole('group', { name: 'Delete the payment to Harbor Finch Supply?' });
      await expect(question).toBeVisible();
      await question.scrollIntoViewIfNeeded();
      await shot(page, 'delete-confirm');
    });

    test('a paid check without a number has no check to preview; a tax reservation is not labeled saved for printing', async ({ page }) => {
      const paidNoNumber = { ...draft, id: 36, payable_to: 'Island Freight', paid_at: '2026-12-02T00:00:00Z', check_status: 'paid' };
      const reserved = { ...draft, id: 37, payable_to: 'Treasurer of Guam', check_type: 'tax_deposit', amount: 412.4,
        payment_period_type: 'pay_period', pay_period_id: 5, liability_payment: true };
      await mockApi(page, [], [reserved, paidNoNumber]);
      await page.goto('/checks-payments');
      if (viewport.width < 1024) await page.getByRole('button', { name: 'Filter', exact: true }).click();
      await page.getByRole('combobox', { name: 'Filter payments by status' }).selectOption('all');

      const paidRow = page.locator('div.divide-y > div').filter({ hasText: 'Island Freight' });
      await expect(paidRow.getByText('No check number', { exact: true })).toBeVisible();
      await expect(paidRow.getByText(/Draft/)).toHaveCount(0);
      const blocked = await paymentAction(paidRow, /^Preview/);
      await expect(blocked).toHaveAttribute('aria-disabled', 'true');
      await expect(blocked).toContainText('Paid without a check number, so there is no check to preview');
      await page.keyboard.press('Escape');

      const reservedRow = page.locator('div.divide-y > div').filter({ hasText: 'Reserves taxes owed' });
      await expect(reservedRow.getByText('Reserves taxes owed')).toBeVisible();
      await expect(reservedRow.getByText('Draft · no check number yet')).toBeVisible();
      await expect(reservedRow.getByText('Saved for printing', { exact: true })).toHaveCount(0);
      await page.getByText('Reserves taxes owed').scrollIntoViewIfNeeded();
      await shot(page, 'no-check-to-preview');
    });

    test('a paid check without a number recorded through the catch-up previews as a historical record', async ({ page }) => {
      const caughtUp = { ...draft, id: 38, payable_to: 'Harbor Finch Supply', paid_at: '2026-12-02T00:00:00Z', check_status: 'paid',
        issued_outside_app: true, caught_up: true };
      const paidNoNumber = { ...draft, id: 36, payable_to: 'Island Freight', paid_at: '2026-12-02T00:00:00Z', check_status: 'paid' };
      await mockApi(page, [], [caughtUp, paidNoNumber]);
      await page.goto('/checks-payments');
      if (viewport.width < 1024) await page.getByRole('button', { name: 'Filter', exact: true }).click();
      await page.getByRole('combobox', { name: 'Filter payments by status' }).selectOption('all');

      // Not caught up: still no check to preview.
      const paidRow = page.locator('div.divide-y > div').filter({ hasText: 'Island Freight' });
      await expect(await paymentAction(paidRow, /^Preview/)).toHaveAttribute('aria-disabled', 'true');
      await page.keyboard.press('Escape');
      const caughtUpRow = page.locator('div.divide-y > div').filter({ hasText: 'Harbor Finch Supply' });
      await expect(caughtUpRow.getByText('No check number', { exact: true })).toBeVisible();
      const preview = await paymentAction(caughtUpRow, 'Preview');
      await expect(preview).not.toHaveAttribute('aria-disabled');
      const pdf = page.waitForRequest((request) => request.url().includes('/non_employee_checks/38/check_pdf'));
      await preview.click();
      await pdf;
      const dialog = page.getByRole('dialog');
      const pageCanvas = dialog.getByLabel('Page 1 preview');
      await expect(pageCanvas).toHaveAttribute('aria-hidden', 'false');
      // The check face (and its watermark) sits at the bottom of the page.
      await pageCanvas.evaluate((el) => el.scrollIntoView({ block: 'end' }));
      await shot(page, 'caught-up-preview');
    });

    test('liability Prepare leaves the check number blank and offers the suggestion', async ({ page }) => {
      const creates = await mockApi(page, []);
      await page.goto('/checks-payments?tab=taxes-owed');
      await page.getByRole('button', { name: /^Prepare \$412\.40/ }).click();
      const number = page.getByRole('textbox', { name: 'Check number' });
      await expect(page.getByRole('button', { name: 'Use #3147' })).toBeVisible();
      await expect(number).toHaveValue('');
      await number.scrollIntoViewIfNeeded();
      await shot(page, 'prepare-blank-number');

      await page.getByRole('button', { name: 'Prepare payment' }).click();
      await expect(page.getByText(/saved without a number/)).toBeVisible();
      expect(creates[0]).not.toHaveProperty('suggested_check_number');
      expect((creates[0] as { non_employee_check: Record<string, unknown> }).non_employee_check).not.toHaveProperty('check_number');
    });

    test('a question about values changed while saving is dropped, never authorizing the new ones', async ({ page }) => {
      let answer!: () => void;
      const wait = new Promise<void>((resolve) => { answer = resolve; });
      const message = 'A Vendor check for $25.00 to Harbor Finch Supply already exists (#03146).';
      const creates = await mockApi(page, [{ status: 409, wait, json: { code: 'possible_duplicate_payment', error: message, existing: {
        id: 33, check_number: '03146', description: 'Vendor check', amount: '25.0', link: { path: '/checks-payments?payment=33', label: 'Open it' } },
        duplicate_token: 'question-1' } }]);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      await choosePaymentType(page, 'vendor');
      await expect(page.getByRole('textbox', { name: 'Check number' })).toHaveValue('3147');
      await page.getByRole('textbox', { name: 'Payable to' }).fill('Harbor Finch Supply');
      const amount = page.getByPlaceholder('e.g., 256.78');
      await amount.fill('25');
      await page.getByRole('button', { name: 'Create payment' }).click();
      await expect.poll(() => creates.length).toBe(1);
      await amount.fill('50');
      answer();

      await expect(page.getByText(/The form changed while saving/)).toBeVisible();
      await expect(page.getByText(message)).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Create anyway' })).toHaveCount(0);
      await page.getByText(/The form changed while saving/).scrollIntoViewIfNeeded();
      await shot(page, 'form-changed-while-saving');
    });

    test('a FIT check already paid without a number offers nothing to fill in or preview', async ({ page }) => {
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: `import { mountNonEmployeeChecksPanelHarness } from '/e2e/fixtures/non-employee-checks-panel-harness.tsx'; mountNonEmployeeChecksPanelHarness({ paidFit: true });` });
      const field = page.getByRole('textbox', { name: 'Check number for Treasurer of Guam' });
      await expect(field).toHaveValue('');
      await expect(page.getByRole('button', { name: 'Fill in FIT number' })).toHaveCount(0);
      await expect(page.getByRole('button', { name: 'Make income tax check' })).toHaveCount(0);
      const preview = page.getByRole('button', { name: 'Preview' }).nth(1);
      await expect(preview).toBeDisabled();
      await expect(preview).toHaveAttribute('title', 'Paid without a check number, so there is no check to preview');
      await shot(page, 'paid-fit-no-fill', { fullPage: true });
    });

    test('Fill in FIT number fills a hand-entered deposit draft in place; a used number names the check', async ({ page }) => {
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: `import { mountNonEmployeeChecksPanelHarness } from '/e2e/fixtures/non-employee-checks-panel-harness.tsx'; mountNonEmployeeChecksPanelHarness({ manualDeposit: true, conflictOnSave: true });` });
      await page.getByRole('button', { name: 'Fill in FIT number' }).click();
      const field = page.getByRole('textbox', { name: 'Check number for Treasurer of Guam' });
      await expect(field).toHaveValue('3147');
      await expect(page.getByRole('textbox', { name: /^Check number for / })).toHaveCount(2);
      expect(await page.evaluate(() => (window as unknown as { __panelHarnessCalls?: unknown }).__panelHarnessCalls)).toEqual({ generate: 0, saves: 0 });
      // The "filled in" notice stays until dismissed; close it so it doesn't cover the rows.
      await expect(page.getByText(/is filled in for the FIT check/)).toBeVisible();
      await page.getByRole('region', { name: 'Notifications' }).getByRole('button', { name: 'Dismiss notification' }).click();
      await field.evaluate((element) => element.scrollIntoView({ block: 'center' }));
      await shot(page, 'fit-draft-filled');

      await page.getByRole('button', { name: 'Save check numbers' }).click();
      await expect(page.getByText(/already used by the GRT check for November 2026/)).toBeVisible();
      const link = page.getByRole('link', { name: 'Open that check' });
      await expect(link).toHaveAttribute('href', '/checks-payments?payment=31');
      await link.evaluate((element) => element.scrollIntoView({ block: 'center' }));
      // Let the notice finish its entrance before the screenshot.
      await page.waitForTimeout(600);
      await shot(page, 'worksheet-conflict-link');
      expect(await page.evaluate(() => (window as unknown as { __panelHarnessCalls?: unknown }).__panelHarnessCalls)).toEqual({ generate: 0, saves: 1 });
    });
  });
}
