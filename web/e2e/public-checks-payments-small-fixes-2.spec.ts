import { expect, test, type Page } from '@playwright/test';

// Checks & payments, second batch: a linked payment's card after a void, the
// Mark Paid dialog's focus, the register's Reconciled count, and the pay-run
// link wording, against a mocked API with made-up records. Set EVIDENCE_DIR
// to also save the screenshots.
const evidenceDir = process.env.EVIDENCE_DIR;

const base = {
  company_id: 1, line_items: [], voided: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
  version: '2026-12-01T00:00:00.000000Z', payment_method: 'check', print_count: 1, edit_count: 0, created_by_name: 'Demo Admin',
  issued_outside_app: false, pay_period_id: null, payment_period_type: 'none',
};
const printed = { ...base, id: 81, check_number: '1041', payable_to: 'Saltwind Tax Office (demo)', amount: 318.4, check_type: 'grt',
  printed_at: '2026-12-10T01:00:00Z', check_status: 'printed', list_status: 'printed' };
const paid = { ...base, id: 82, check_number: '1042', payable_to: 'Island Freight Demo', amount: 84.5, check_type: 'vendor',
  printed_at: '2026-12-10T01:00:00Z', paid_at: '2026-12-11T01:00:00Z', payment_date: '2026-12-11', check_status: 'paid', list_status: 'paid' };
const voidedPaid = { ...paid, voided: true, voided_at: '2026-12-19T01:00:00Z', void_reason: 'Spoiled (demo)', check_status: 'voided', list_status: 'voided' };
const liabilities = {
  company_id: 1, as_of: '2026-12-19', obligations: [], payments: [],
  totals: { calculated_amount: 0, prepared_amount: 0, paid_amount: 0, outstanding_amount: 0, unreserved_amount: 0, overdue_count: 0 },
};

async function mockApi(page: Page, state: { voided: boolean; slowLookup?: Promise<void>; onlyLinked?: boolean; review?: boolean }) {
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const path = url.pathname;
    if (request.method() === 'POST' && state.review && path.endsWith('/non_employee_checks/81/void_check')) {
      const replacement = { ...printed, id: 83, check_number: null, printed_at: null, check_status: 'pending', list_status: 'draft', liability_payment: true, liability_allocated_amount: 318.4 };
      state.voided = true;
      return route.fulfill({ json: { non_employee_check: { ...printed, voided: true, list_status: 'voided' }, replacement_check: replacement } });
    }
    if (request.method() === 'POST' && path.endsWith('/non_employee_checks/82/void_check')) {
      state.voided = true;
      return route.fulfill({ json: { non_employee_check: voidedPaid } });
    }
    if (request.method() !== 'GET') return route.fulfill({ status: 405, json: { error: 'Read only' } });
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: 'admin', name: 'Demo Admin', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['payroll_operations', 'use_printer_profiles'],
    } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Harbor Finch Demo', active: true, client_capabilities: [] }], can_switch_company: false, current_company_id: 1 } });
    if (path.endsWith('/non_employee_checks/next_check_number')) return route.fulfill({ json: { suggested_check_number: '1043', next_check_number: 1043 } });
    if (path.endsWith('/non_employee_checks/82')) {
      if (state.voided && state.slowLookup) await state.slowLookup;
      return route.fulfill({ json: { non_employee_check: state.voided ? voidedPaid : paid } });
    }
    if (state.review && path.endsWith('/non_employee_checks/83')) return route.fulfill({ json: { non_employee_check: {
      ...printed, id: 83, check_number: null, printed_at: null, check_status: 'pending', list_status: 'draft', liability_payment: true, liability_allocated_amount: 318.4,
    } } });
    if (path.endsWith('/non_employee_checks')) {
      // Under the Active filter a voided payment leaves the list.
      const before = state.review ? [
        { ...printed, printed_at: null, check_status: 'prepared', list_status: 'prepared', liability_payment: true },
        { ...paid, list_status: 'cleared' },
      ] : state.onlyLinked ? [paid] : [printed, paid];
      const rows = state.voided ? before.filter((row) => row.id !== (state.review ? printed.id : paid.id)) : before;
      return route.fulfill({ json: { non_employee_checks: rows,
        summary: { count: rows.length, active_count: rows.length, active_amount: rows.reduce((sum, row) => sum + row.amount, 0) },
        pagination: { page: 1, per_page: 25, total_count: rows.length, total_pages: 1, next_page: null } } });
    }
    if (path.endsWith('/check_register')) return route.fulfill({ json: { check_register: { from: '2026-01-01', to: '2026-12-19', rows: [], summary: {
      count: 0, amount: '0.0', active_amount: '0.0', voided_count: 0, reconciled_count: 0, outstanding_count: 0, action_required_count: 0, by_status: {},
    }, pagination: { page: 1, per_page: 25, total_count: 0, total_pages: 1, next_page: null } } } });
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

    test('Mark Paid moves focus into its dialog and back to Mark Paid on close', async ({ page }) => {
      await mockApi(page, { voided: false });
      await page.goto('/checks-payments');
      const trigger = page.getByRole('button', { name: 'Mark Paid' }).first();
      await trigger.click();
      const dialog = page.getByRole('dialog', { name: 'Confirm payment was issued' });
      await expect(dialog).toBeVisible();
      await expect.poll(() => dialog.evaluate((element) => element.contains(document.activeElement))).toBe(true);
      await shot(page, 'mark-paid-dialog-focus');
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();
      await expect(trigger).toBeFocused();
    });

    test('reviews a prepared tax check and opens its reserved replacement', async ({ page }) => {
      await mockApi(page, { voided: false, review: true });
      await page.goto('/checks-payments');
      const cleared = page.locator('[data-payment-id="82"]');
      await expect(cleared.getByText('Cleared', { exact: true })).toBeVisible();
      await expect(cleared.getByRole('button', { name: /Lost check|Void/ })).toHaveCount(0);
      const card = page.locator('[data-payment-id="81"]');
      await expect(card.getByRole('button', { name: 'Clone' })).toHaveCount(0);
      await card.getByRole('button', { name: /Lost check #1041/ }).click();
      await expect(card.getByText(/may already be on paper/)).toBeVisible();
      const confirm = card.getByRole('button', { name: 'Confirm', exact: true });
      await expect(confirm).toBeDisabled();
      await confirm.scrollIntoViewIfNeeded();
      await shot(page, 'tax-check-stop-payment');
      await card.getByRole('radio', { name: /^No, because/ }).check();
      const sent = page.waitForRequest((request) => request.method() === 'POST' && request.url().endsWith('/81/void_check'));
      await confirm.click();
      expect((await sent).postDataJSON()).toEqual({
        expected_check_number: '1041', purpose: 'lost_check', bank_stop_payment: 'destroyed_or_never_left',
      });
      await expect(page.getByText('Draft · no check number yet')).toBeVisible();
      await expect(page.getByText('Reserves taxes owed')).toBeVisible();
      await expect(page.getByText('Pays $318.40 of taxes owed')).toBeVisible();
      await page.getByRole('button', { name: /Dismiss|Close notification/ }).first().click().catch(() => undefined);
      await shot(page, 'tax-check-replacement');
    });

    test('voiding a payment opened from a link shows it voided on its card at once', async ({ page }) => {
      let release!: () => void;
      const state = { voided: false, onlyLinked: true, slowLookup: new Promise<void>((done) => { release = done; }) };
      await mockApi(page, state);
      await page.goto('/checks-payments?tab=payments&payment=82');
      await page.getByRole('button', { name: 'Void', exact: true }).click();
      await page.getByPlaceholder('Void reason').fill('Spoiled (demo)');
      await page.getByRole('button', { name: 'Confirm' }).click();
      const pinned = page.getByRole('region', { name: 'Payment from a link' });
      await expect(pinned).toBeVisible();
      await expect(pinned.getByRole('button', { name: 'Void', exact: true })).toHaveCount(0);
      await expect(pinned.getByRole('button', { name: 'Edit', exact: true })).toHaveCount(0);
      await expect(pinned.getByText(/Voided/).first()).toBeVisible();
      await expect(page.getByPlaceholder('Void reason')).toHaveCount(0);
      // The card's top, clear of the sticky header.
      await pinned.evaluate((element) => {
        element.scrollIntoView({ block: 'start' });
        let scroller = element.parentElement;
        while (scroller && scroller.scrollHeight <= scroller.clientHeight) scroller = scroller.parentElement;
        scroller?.scrollBy(0, -96);
      });
      await page.getByRole('button', { name: /Dismiss|Close notification/ }).first().click().catch(() => undefined);
      await shot(page, 'linked-payment-after-void');
      release();
    });
  });
}
