import { expect, test, type Page } from '@playwright/test';
import { choosePaymentType } from './helpers/payment-rows';

// The new-payment form on Checks & payments, filled in from a saved payee or
// a payment template, against a mocked API with made-up records. Set
// EVIDENCE_DIR to also save the screenshots.
const evidenceDir = process.env.EVIDENCE_DIR;

const stamp = { deactivated_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z' };
const templates = [
  { id: 1, name: 'Monthly GRT', check_payee_id: 10, payee_name: 'Treasurer of Guam', payee_active: true, check_type: 'grt',
    payment_period_type: 'month', memo_pattern: 'GRT {Month} {Year}', memo_example: 'GRT November 2026', default_description: null, active: true, ...stamp },
  { id: 2, name: 'Quarterly SWICA', check_payee_id: 10, payee_name: 'Treasurer of Guam', payee_active: true, check_type: 'swica',
    payment_period_type: 'quarter', memo_pattern: 'SWICA {Quarter} {Year}', memo_example: 'SWICA Q3 2026', default_description: null, active: true, ...stamp },
  { id: 3, name: 'Retired template', check_payee_id: 11, payee_name: 'Harbor Finch Supply', payee_active: true, check_type: 'vendor',
    payment_period_type: 'none', memo_pattern: null, memo_example: null, default_description: null, active: false, ...stamp },
];
const payees = [
  { id: 10, name: 'Treasurer of Guam', default_check_type: 'grt', active: true, ...stamp },
  { id: 11, name: 'Harbor Finch Supply', default_check_type: 'vendor', active: true, ...stamp },
  { id: 12, name: 'Old Reef Vendor', default_check_type: null, active: false, ...stamp },
];
const prefill = {
  check_payment_template_id: 1, check_payee_id: 10, payable_to: 'Treasurer of Guam', check_type: 'grt',
  payment_period_type: 'month', tax_year: 2026, tax_month: 11, tax_quarter: null,
  memo: 'GRT November 2026', description: null, period_defaulted: true,
};
const created = {
  id: 40, company_id: 1, pay_period_id: null, check_number: '3147', payable_to: 'Treasurer of Guam', amount: 3156.77, check_type: 'grt',
  payment_method: 'check', payment_period_type: 'month', tax_year: 2026, tax_month: 11, payment_date: '2026-12-19', check_status: 'pending',
  line_items: [], voided: false, print_count: 0, edit_count: 0, version: '2026-12-19T00:00:00.000000Z', ...stamp,
};
const liabilities = {
  company_id: 1, as_of: '2026-12-19', obligations: [], payments: [],
  totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, unreserved_amount: 0, overdue_count: 0 },
};
const register = { from: '2026-01-01', to: '2026-12-19', rows: [], summary: { count: 0, amount: '0', reconciled_count: 0, outstanding_count: 0, action_required_count: 0, by_status: {} } };

async function mockApi(page: Page) {
  const creates: unknown[] = [];
  let lastCreated = created;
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
      const body = request.postDataJSON() as { non_employee_check?: { payable_to?: string } };
      creates.push(body);
      // The saved payment carries the payee as sent.
      lastCreated = { ...created, payable_to: body.non_employee_check?.payable_to ?? created.payable_to };
      return route.fulfill({ status: 201, json: { non_employee_check: lastCreated } });
    }
    if (path.endsWith('/non_employee_checks/40')) return route.fulfill({ json: { non_employee_check: lastCreated } });
    if (path.endsWith('/non_employee_checks')) return route.fulfill({ json: { non_employee_checks: [] } });
    if (path.endsWith('/check_payment_templates/1/prefill')) return route.fulfill({ json: { prefill } });
    if (path.endsWith('/check_payment_templates')) return route.fulfill({ json: { check_payment_templates: templates, memo_placeholders: ['{Month}', '{Quarter}', '{Year}'], can_manage: true } });
    if (path.endsWith('/check_payees')) return route.fulfill({ json: { check_payees: payees, can_manage: true } });
    if (path.endsWith('/check_register')) return route.fulfill({ json: { check_register: register } });
    if (path.includes('/remittance_recording')) return route.fulfill({ status: 404, json: { error: 'Not enabled' } });
    if (path.endsWith('/payroll_liability_center')) return route.fulfill({ json: { payroll_liability_center: liabilities } });
    return route.fulfill({ json: {} });
  });
  return creates;
}

async function shot(page: Page, name: string) {
  const width = page.viewportSize()?.width ?? 0;
  const sideways = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(sideways, 'no sideways scrolling').toBeLessThanOrEqual(1);
  if (evidenceDir) await page.screenshot({ path: `${evidenceDir}/${name}-${width}.png` });
}

for (const viewport of [{ width: 1280, height: 900 }, { width: 390, height: 844 }]) {
  test.describe(`at ${viewport.width}px`, () => {
    test.use({ viewport });

    test('picks a template, edits the prefilled form, asks before a clear loses edits, and saves through create', async ({ page }) => {
      const creates = await mockApi(page);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      await expect(page.getByRole('textbox', { name: 'Check number' })).toHaveValue('3147');

      const picker = page.getByRole('combobox', { name: 'Start from a saved payee or template' });
      await picker.click();
      const list = page.getByRole('listbox', { name: 'Saved payees and templates' });
      await expect(list.getByRole('option')).toHaveCount(4);
      await expect(list).not.toContainText('Retired template');
      await expect(list).not.toContainText('Old Reef Vendor');
      await shot(page, '01-picker-open');

      // Search, then pick with the keyboard.
      await picker.fill('grt');
      await expect(list.getByRole('option')).toHaveCount(1);
      await picker.press('Enter');
      await expect(page.getByRole('textbox', { name: 'Memo' })).toHaveValue('GRT November 2026');
      await expect(page.getByRole('textbox', { name: 'Payable to' })).toHaveValue('Treasurer of Guam');
      await expect(page.getByRole('combobox', { name: 'Tax month' })).toHaveValue('11');
      await expect(page.getByPlaceholder('e.g., 256.78')).toHaveValue('');
      await expect(page.getByText(/Filled in Payable to, What it’s for, Tax\/reporting period and Memo from the template “Monthly GRT”/)).toBeVisible();
      await page.getByPlaceholder('e.g., 256.78').fill('3156.77');
      await page.getByText(/Filled in Payable to/).scrollIntoViewIfNeeded();
      await shot(page, '02-template-prefilled');

      // Edit a prefilled field, then Clear asks first.
      await page.getByRole('textbox', { name: 'Memo' }).fill('GRT November 2026 (amended)');
      await page.getByRole('button', { name: 'Clear Monthly GRT' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText('Clear “Monthly GRT”?')).toBeVisible();
      await expect(dialog.getByText(/Your changes to Memo would be lost/)).toBeVisible();
      // The dialog fades in; capture it once it has settled.
      await page.waitForTimeout(500);
      await shot(page, '03-clear-asks-first');
      await dialog.getByRole('button', { name: 'Keep my changes' }).click();
      await expect(page.getByRole('textbox', { name: 'Memo' })).toHaveValue('GRT November 2026 (amended)');

      await page.getByRole('button', { name: 'Create payment' }).click();
      await expect(page.getByText('Check to Treasurer of Guam created.')).toBeVisible();
      expect(creates).toHaveLength(1);
      expect(creates[0]).toMatchObject({ suggested_check_number: '3147', non_employee_check: {
        payable_to: 'Treasurer of Guam', check_type: 'grt', amount: 3156.77, memo: 'GRT November 2026 (amended)',
        payment_period_type: 'month', tax_year: 2026, tax_month: 11, check_number: '3147', payment_method: 'check',
      } });
      expect(JSON.stringify(creates[0])).not.toMatch(/template|check_payee/);
      // The page lands on the new payment, outlined, instead of leaving it far down the list.
      await expect(page).toHaveURL(/payment=40/);
      const landed = page.getByRole('region', { name: 'Payment from a link' });
      await expect(landed.getByText('Your new payment. It isn’t on this page of the list.')).toBeVisible();
      await expect(landed.locator('[data-linked-payment]')).toBeInViewport();
      await page.getByRole('button', { name: /Dismiss|Close notification/ }).first().click().catch(() => undefined);
      await shot(page, '05-new-payment-landed');
    });

    test('keeps the note on the period the form has, with Payable to wide enough and Memo in view', async ({ page }) => {
      await mockApi(page);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      // A new GRT payment starts on the month before, like the template does.
      await choosePaymentType(page, 'grt');
      const month = page.getByRole('combobox', { name: 'Tax month' });
      const lastMonth = await page.evaluate(() => {
        const [year, monthNow] = new Intl.DateTimeFormat('en-CA', { timeZone: 'Pacific/Guam', year: 'numeric', month: '2-digit' }).format(new Date()).split('-').map(Number);
        return { month: String(monthNow === 1 ? 12 : monthNow - 1), year: String(monthNow === 1 ? year - 1 : year) };
      });
      await expect(month).toHaveValue(lastMonth.month);
      await expect(page.getByRole('textbox', { name: 'Tax year' })).toHaveValue(lastMonth.year);

      const picker = page.getByRole('combobox', { name: 'Start from a saved payee or template' });
      await picker.click();
      await page.getByRole('option', { name: /Monthly GRT/ }).click();
      await expect(page.getByText(/The period is November 2026, the last full month/)).toBeVisible();
      await month.selectOption('10');
      await expect(page.getByText(/You changed the period to October 2026\./)).toBeVisible();
      await expect(page.getByText(/The period is November 2026/)).toHaveCount(0);
      const memo = page.getByRole('textbox', { name: 'Memo' });
      await expect(memo).toHaveValue('GRT October 2026');
      // The payee's name fits its field, and the memo that changed is on screen.
      const payee = page.getByRole('textbox', { name: 'Payable to' });
      const fits = () => payee.evaluate((input) => input.scrollWidth <= input.clientWidth);
      // The common payee always fits, at every width.
      await payee.fill('Treasurer of Guam');
      expect(await fits()).toBe(true);
      if (viewport.width >= 1024) {
        // At laptop width (where it was cut off) Payable to has two columns, so a long name fits too.
        await payee.fill('Treasurer of Guam - Department of Revenue');
        expect(await fits()).toBe(true);
      } else {
        // A phone stacks the fields: Payable to already takes the card's full
        // width. Its 16px text (smaller makes iOS zoom the page) fits about
        // 35-40 characters, depending on the system font, so a longer name
        // scrolls inside the field, like any phone text field. The saved
        // payment's card then shows the whole name, wrapped.
        const [field, grid] = await payee.evaluate((input) => [
          input.getBoundingClientRect().width,
          input.closest('.grid')!.getBoundingClientRect().width,
        ]);
        expect(Math.abs(field - grid)).toBeLessThanOrEqual(1);
        await payee.fill('Treasurer of Guam - Department of Revenue');
        await expect(payee).toHaveValue('Treasurer of Guam - Department of Revenue');
      }
      await page.getByText(/You changed the period/).scrollIntoViewIfNeeded();
      // At laptop width the memo sits beside the payee, in view with the note.
      // A phone stacks every field, so there it is a short scroll down.
      if (viewport.width >= 1024) await expect(memo).toBeInViewport();
      await shot(page, '06-template-month-changed');

      // Once saved, the payment's card shows the whole name, wrapped if it must, at every width.
      await page.getByPlaceholder('e.g., 256.78').fill('3156.77');
      await page.getByRole('button', { name: 'Create payment' }).click();
      const card = page.getByRole('region', { name: 'Payment from a link' });
      const name = card.locator('[data-linked-payment]').getByText('Treasurer of Guam - Department of Revenue', { exact: true }).first();
      await expect(name).toBeVisible();
      expect(await name.evaluate((element) => element.scrollWidth <= element.clientWidth + 1)).toBe(true);
    });

    test('keeps the saved list closed after Replace, so it never covers the filled fields', async ({ page }) => {
      await mockApi(page);
      await page.goto('/checks-payments');
      await page.getByRole('button', { name: 'New payment' }).click();
      await page.getByRole('textbox', { name: 'Memo' }).fill('My own memo');
      const picker = page.getByRole('combobox', { name: 'Start from a saved payee or template' });
      await picker.click();
      await page.getByRole('option', { name: /Monthly GRT/ }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText('Replace what you typed?')).toBeVisible();
      await dialog.getByRole('button', { name: 'Replace' }).click();
      await expect(page.getByRole('textbox', { name: 'Memo' })).toHaveValue('GRT November 2026');
      await expect(dialog).toBeHidden();
      await expect(picker).toBeFocused();
      // Give a reopen time to happen before checking it didn't.
      await page.waitForTimeout(400);
      await expect(page.getByRole('listbox', { name: 'Saved payees and templates' })).toBeHidden();
      await expect(picker).toHaveAttribute('aria-expanded', 'false');
      await expect(page.getByRole('textbox', { name: 'Payable to' })).toBeVisible();
      await shot(page, '04-after-replace-list-closed');
    });
  });
}
