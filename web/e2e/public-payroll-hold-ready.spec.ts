import { expect, test, type Locator, type Page } from '@playwright/test';

// What people meet while a committed payroll is on a payment hold, on the real
// pages with a mocked API, made-up people and round amounts. Set EVIDENCE_DIR
// to save a picture of each step; with EVIDENCE_BEFORE=1 only the pictures are
// taken, so the same file can photograph an older version of the pages.
const evidenceDir = process.env.EVIDENCE_DIR;
const before = process.env.EVIDENCE_BEFORE === '1';

const SENTENCES = {
  payroll_source_unconfirmed: "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. An Organization Admin needs to check whether those hours were already paid before payment is released.",
  payroll_source_changed: 'Time changed after this payroll was committed. An admin must approve and link the late-correction plan before payment is released.',
};
const RELOAD_SENTENCE = 'Time or a paycheck changed while you were reviewing. Reload the hours and try again.';
type Hold = keyof typeof SENTENCES;
type Scene = { rule?: 'on' | 'off'; hold?: Hold; admin?: boolean; canWrite?: boolean; printed?: boolean; voided?: boolean };
const RECORD_LATER = 'If you already sent this payment, record it once the hold is cleared.';

const confirmation = { confirmed_at: '2026-11-20T02:00:00Z', confirmed_by_name: 'Orla Fernwood', reason: 'Checked the paper timesheets for both workers.', worker_decisions: [] };
const cleared = { state: 'confirmed', code: null as unknown as Hold, release_allowed: true, confirm_allowed: false, confirmation_workers: [], confirmation,
  message: "Time for this payroll was confirmed and hasn't changed since." };
const worker = (employee_id: number, employee_name: string, clocked_hours: string) => ({
  employee_id, employee_name, work_dates: ['2026-11-03'], clocked_hours, shift_statuses: { approved: 1 }, on_this_payroll: true, paid_hours: '80.0', entry_count: 2,
});

function freshness({ rule = 'on', hold = 'payroll_source_unconfirmed' }: Scene, digest = 'a') {
  const changed = hold === 'payroll_source_changed';
  return {
    hold_rule: rule, applies: true, state: changed ? 'stale' : 'unsealed', code: hold, message: SENTENCES[hold],
    stage: 'release_confirmation', stage_label: 'release', commit_allowed: false, release_allowed: false, disposition_allowed: false,
    confirm_allowed: !changed, original_payday_passed: true, expected_source_digest: digest.repeat(64), today: '2026-11-20', latest_deliver_by: '2026-12-04',
    paying_paths: [{ key: 'next_regular_payroll', label: 'Next regular payroll' }], eligible_target_pay_periods: [],
    changes: changed ? [{ employee_id: 7, employee_name: 'Quill Moonfield', work_date: '2026-11-03', change: 'changed' }] : [], dispositions: [],
    confirmation_workers: changed ? [] : [worker(7, 'Quill Moonfield', digest === 'a' ? '8.0' : '6.0'), worker(9, 'Zephyr Ashgrove', '4.0')],
    confirmation: null as typeof confirmation | null, accepted_corrections_awaiting_delivery: [], awaiting_delivery_count: 0,
  };
}

const item = {
  id: 3, employee_id: 7, employee_name: 'Quill Moonfield', company_id: 1, employment_type: 'hourly', pay_rate: 10, hours_worked: 80, overtime_hours: 0,
  gross_pay: 800, net_pay: 700, total_deductions: 100, withholding_tax: 40, check_number: '5101', check_status: 'printed', effective_payment_delivery_method: 'paper_check',
};
const payPeriod = { id: 703, company_id: 1, start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', status: 'committed', cycle: 'regular',
  run_purpose: 'regular', updated_at: '2026-11-20T00:00:00Z', payroll_items: [item] };
const taxCheck = {
  id: 5, pay_period_id: 703, company_id: 1, payable_to: 'Treasurer of Guam', amount: 100, check_type: 'tax_deposit', check_number: '9050', payment_method: 'check',
  payment_period_type: 'pay_period', line_items: [], print_count: 0, edit_count: 0, printed_at: null, voided: false, check_status: 'unprinted', list_status: 'draft',
  created_by_name: 'Orla Fernwood', issued_outside_app: false, payment_date: '2026-11-20', created_at: '2026-11-20T00:00:00Z', updated_at: '2026-11-20T00:00:00Z', version: 'v1',
  pay_period: { id: 703, start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20' },
};
const registerRow = {
  source_type: 'payroll_item', source_id: 3, pay_period_id: 703, committed_payroll: true, check_number: '5101', previous_check_numbers: [], payee: 'Quill Moonfield', amount: '700.00',
  register_date: '2026-11-20', status: 'unprepared', reconciliation_status: 'outstanding', issue_state: 'planned', issue_state_on: '2026-11-20', issued_on: null, issued_by: null,
  issuance_method: null, issuance_reference: null, issued_outside_app: false, latest_reconciliation_event: null,
};

async function mockApi(page: Page, scene: Scene) {
  const { rule = 'on', hold = 'payroll_source_unconfirmed', admin = true, canWrite = true, printed = false, voided = false } = scene;
  const on = rule === 'on';
  const state = { freshness: freshness(scene) as ReturnType<typeof freshness>, confirm: async (): Promise<{ status: number; json: unknown }> => ({ status: 500, json: {} }) };
  // The server names the hold on a refusal only while the rule is on.
  const refusal = { status: 422, json: { error: SENTENCES[hold], ...(on ? { code: hold, pay_period_id: 703 } : {}) } };
  const check = { id: 3, pay_period_id: 703, employee_id: 7, employee_name: 'Quill Moonfield', check_number: '5101', check_status: 'printed', reconciliation_status: 'prepared',
    check_print_count: 1, check_printed_at: '2026-11-20T00:00:00Z', check_prepared_at: '2026-11-20T00:00:00Z', voided: false, voided_at: null, void_reason: null,
    reprint_of_check_number: null, gross_pay: 800, net_pay: 700, events: [], source_payment_blocker: SENTENCES[hold], source_payment_hold_code: hold,
    // A voided check carries no hold of its own.
    ...(voided ? { voided: true, check_status: 'voided', voided_at: '2026-11-21T00:00:00Z', void_reason: 'Damaged', source_payment_blocker: null, source_payment_hold_code: null } : {}) };
  const payment = printed ? { ...taxCheck, printed_at: '2026-11-20T01:00:00Z', print_count: 1, check_status: 'printed', list_status: 'printed' } : taxCheck;
  const row = printed ? { ...registerRow, status: 'prepared', issue_state: 'printed' } : registerRow;
  await page.clock.setFixedTime(new Date('2026-12-01T02:00:00Z'));
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path.endsWith('/source_freshness/confirmation')) return route.fulfill(await state.confirm());
    if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
      id: 1, role: admin ? 'org_admin' : 'manager', name: 'Orla Fernwood', email: 'orla@example.test', company_id: 1, organization_id: 1, assigned_company_ids: [1],
      capabilities: ['payroll_operations', 'use_printer_profiles', ...(admin ? ['approve_late_time_correction', 'confirm_payroll_time_source'] : [])] } } });
    if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [{ id: 1, name: 'Harbor Finch Demo', organization_id: 1, active: true, payroll_environment: 'live',
      ...(canWrite ? {} : { workspace_can_write: false }) }], current_company_id: 1, can_switch_company: false } });
    if (path.endsWith('/companies/1')) return route.fulfill({ json: { company: { id: 1, name: 'Harbor Finch Demo' } } });
    if (path.endsWith('/comparison')) return route.fulfill({ status: 404, json: { error: 'No prior period' } });
    if (path.endsWith('/cable_ticket')) return route.fulfill({ status: 403, json: { error: 'Live updates unavailable' } });
    if (path.endsWith('/pay_periods/703')) return route.fulfill({ json: { pay_period: payPeriod } });
    if (path.endsWith('/pay_periods/703/source_freshness')) return route.fulfill({ json: { source_freshness: state.freshness } });
    if (path.endsWith('/pay_periods/703/checks')) return route.fulfill({ json: { checks: [check], direct_deposit_items: [], earnings_statement_items: [],
      meta: { total: 1, unprinted: 0, prepared: 0, printed: 1, delivered: 0, voided: 0, direct_deposit_count: 0, check_stock_type: 'bottom_check', ...(on ? { hold_rule: 'on', payment_hold_code: hold } : {}) } } });
    if (path.endsWith('/check_pdf') || path.endsWith('/payroll_items/3/check')) return route.fulfill(refusal);
    if (path.endsWith('/mark_paid')) return route.fulfill({ ...refusal, json: { ...refusal.json, error: `${SENTENCES[hold]} ${RECORD_LATER}` } });
    if (path.endsWith('/next_check_number')) return route.fulfill({ json: { suggested_check_number: '9051', next_check_number: 9051 } });
    if (path.endsWith('/non_employee_checks')) return route.fulfill({ json: { non_employee_checks: [payment], summary: { count: 1, active_count: 1, active_amount: 100 },
      pagination: { page: 1, per_page: 25, total_count: 1, total_pages: 1, next_page: null } } });
    if (path.endsWith('/check_register')) {
      const none = { count: 0, amount: '0.0' };
      return route.fulfill({ json: { check_register: { from: '2026-11-01', to: '2026-12-01', rows: [{ ...row, ...(on ? { payment_hold_code: hold } : {}) }],
        summary: { count: 1, amount: '700.00', active_amount: '700.00', voided_count: 0, reconciled_count: 0, outstanding_count: 1, action_required_count: 0,
          by_status: { unprepared: { count: 1, amount: '700.00' }, prepared: none, issued: none, cleared: none, replacement_required: none, voided: none, not_reconcilable: none } },
        pagination: { page: 1, per_page: 25, total_count: 1, total_pages: 1, next_page: null } } } });
    }
    if (path.endsWith('/supplemental_pay_periods')) return route.fulfill({ json: { supplemental_pay_periods: [] } });
    if (path.endsWith('/timecards')) return route.fulfill({ json: [] });
    if (path.endsWith('/payroll_field_inputs')) return route.fulfill({ json: { payroll_field_inputs: { fields: [], assignments: [] } } });
    if (path.endsWith('/check_payees')) return route.fulfill({ json: { check_payees: [], can_manage: true } });
    if (path.endsWith('/check_payment_templates')) return route.fulfill({ json: { check_payment_templates: [], memo_placeholders: [], can_manage: true } });
    if (path.includes('/remittance_recording')) return route.fulfill({ status: 404, json: { error: 'Not enabled' } });
    return route.fulfill({ json: { data: [], meta: { total_pages: 1 } } });
  });
  return state;
}

const seen = (page: Page, role: 'button' | 'link', name: string | RegExp): Locator => page.getByRole(role, { name }).filter({ visible: true }).first();
const timeCheck = (page: Page): Locator => page.locator('#payroll-source-freshness');

async function shot(page: Page, name: string): Promise<void> {
  await page.evaluate(() => document.fonts.ready);
  const width = page.viewportSize()?.width ?? 0;
  if (!before) {
    const sideways = await page.evaluate(() => [document.documentElement, ...document.querySelectorAll<HTMLElement>('[role="dialog"]')].map((element) => element.scrollWidth - element.clientWidth));
    for (const extra of sideways) expect(extra, 'no sideways scrolling').toBeLessThanOrEqual(1);
  }
  if (!evidenceDir) return;
  await page.waitForTimeout(300);
  await page.screenshot({ path: `${evidenceDir}/${name}-${before ? 'before' : 'after'}-${width}.png`, animations: 'disabled' });
}

/** The link was followed to the pay run's own time check, and the person can see it. */
async function expectOnTimeCheck(page: Page): Promise<void> {
  await expect(page).toHaveURL(/\/companies\/1\/pay-runs\/703\/work#payroll-source-freshness$/);
  await expect(page.getByRole('dialog')).toHaveCount(0);
  await expect(timeCheck(page)).toBeInViewport();
}

async function openReplaceCheck(page: Page): Promise<void> {
  await page.getByLabel('More actions for Quill Moonfield').filter({ visible: true }).first().click();
  await seen(page, 'button', 'Replace check').click();
}

async function answerAndConfirm(page: Page): Promise<Locator> {
  await seen(page, 'button', 'Review time for this payroll').click();
  const dialog = page.getByRole('dialog', { name: 'Were these hours already paid?' });
  for (const name of ['Quill Moonfield', 'Zephyr Ashgrove']) await dialog.getByRole('radiogroup', { name }).getByRole('radio', { name: 'Already paid in this payroll' }).check();
  await dialog.getByLabel("Why you're sure").fill('Checked the paper timesheets for both workers.');
  await dialog.getByRole('button', { name: 'Confirm time' }).click();
  await expect(dialog.getByRole('alert')).toBeVisible();
  await dialog.getByRole('alert').scrollIntoViewIfNeeded();
  return dialog;
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 900 }]) {
  test.describe(`payroll on hold at ${size.width} px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(size);
      await page.emulateMedia({ reducedMotion: 'reduce' });
    });

    test('Replace check says the new check has to wait, and links to what clears it', async ({ page }) => {
      await mockApi(page, {});
      await page.goto('/companies/1/pay-runs/703/work');
      await expect(timeCheck(page)).toContainText('Printing is paused for this payroll');
      await openReplaceCheck(page);
      const dialog = page.getByRole('dialog', { name: 'Replace check (uncashed)' });
      await expect(dialog).toBeVisible();
      if (before) { await shot(page, 'replace-check'); return; }

      const note = dialog.getByRole('note', { name: 'Payment hold' });
      await expect(note).toContainText("This payroll is on hold. You can fix the amount now. The new check can't be printed until the hold is cleared.");
      // Seen before anything can be typed.
      await expect(note).toBeInViewport();
      await shot(page, 'replace-check');
      await note.getByRole('link', { name: 'Clear the hold' }).press('Enter');
      await expectOnTimeCheck(page);
      await expect(timeCheck(page)).toBeFocused();
      await expect(seen(page, 'button', 'Review time for this payroll')).toBeVisible();
    });

    test('hours that changed while confirming: one sentence, and one button that shows them', async ({ page }) => {
      const state = await mockApi(page, {});
      state.confirm = async () => {
        state.freshness = freshness({}, 'b');
        return { status: 409, json: { error: before ? RELOAD_SENTENCE : 'Time or a paycheck changed while you were reviewing, so nothing was saved.', code: 'payroll_source_changed_again' } };
      };
      await page.goto('/companies/1/pay-runs/703/work');
      const dialog = await answerAndConfirm(page);
      await shot(page, 'confirm-refused');
      if (before) return;

      await expect(dialog.getByRole('alert')).toHaveText('Time or a paycheck changed while you were reviewing, so nothing was saved.');
      await expect(dialog.getByText(/reload|refresh/i)).toHaveCount(0);
      await expect(dialog.getByRole('button', { name: 'Confirm time' })).toHaveCount(0);
      const next = dialog.getByRole('button', { name: 'Show the new hours' });
      await expect(next).toBeFocused();
      await page.keyboard.press('Enter');
      await expect(dialog.getByText('Time changed. Review the updated hours and answer again.')).toBeFocused();
      await expect(dialog.getByText('6 hours')).toBeVisible();
      await expect(dialog.getByRole('radio', { checked: true })).toHaveCount(0);
      await expect(dialog.getByLabel("Why you're sure")).toHaveValue('Checked the paper timesheets for both workers.');
      await shot(page, 'confirm-new-hours');
    });

    test('someone else confirmed first: the page shows their record', async ({ page }) => {
      const state = await mockApi(page, {});
      state.confirm = async () => {
        state.freshness = { ...freshness({}), ...cleared };
        return { status: 409, json: { error: 'Someone already confirmed the time for this payroll.', code: 'payroll_time_already_confirmed' } };
      };
      await page.goto('/companies/1/pay-runs/703/work');
      if (before) return;
      const dialog = await answerAndConfirm(page);
      await expect(dialog.getByRole('alert')).toHaveText("Someone already confirmed the time for this payroll, so your answers weren't saved.");
      await shot(page, 'confirm-already-confirmed');
      await dialog.getByRole('button', { name: 'Show this payroll' }).click();
      await expect(page.getByRole('dialog')).toHaveCount(0);
      await expect(page.getByText(/Time confirmed by Orla Fernwood/).filter({ visible: true }).first()).toBeVisible();
    });

    test('Lost check and a refused tax check say why, and link to what clears it', async ({ page }) => {
      await mockApi(page, {});
      await page.goto('/companies/1/pay-runs/703/checks');
      await seen(page, 'button', 'More for check #5101 for Quill Moonfield').click();
      await page.getByRole('menuitem', { name: /^Lost check/ }).click();
      const dialog = page.getByRole('dialog', { name: /#5101/ });
      await expect(dialog).toBeVisible();
      await shot(page, 'lost-check');
      if (!before) {
        await expect(dialog).toContainText('Review the hours and mark each worker as already paid or still owed.');
        await expect(dialog.getByRole('link', { name: 'Review time for this payroll' })).toBeVisible();
      }
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();

      const tax = page.getByText('Treasurer of Guam').filter({ visible: true }).first();
      await tax.scrollIntoViewIfNeeded();
      const preview = page.getByRole('button', { name: /^Preview/ }).filter({ visible: true }).last();
      await preview.click();
      const toast = page.getByRole('alert').filter({ hasText: 'Time clock hours were recorded' }).filter({ visible: true }).last();
      await expect(toast).toBeVisible();
      await shot(page, 'pay-run-tax-check');
      if (before) return;
      await toast.getByRole('link', { name: 'Review time for this payroll' }).click();
      await expectOnTimeCheck(page);
    });

    test('the check register and a tax payment away from the pay run link back to the hold', async ({ page }) => {
      await mockApi(page, { hold: 'payroll_source_changed' });
      await page.goto('/checks-payments?tab=register');
      const row = page.getByTestId('register-row-payroll_item-3');
      await expect(row).toBeVisible();
      await row.scrollIntoViewIfNeeded();
      await shot(page, 'check-register');
      if (!before) {
        await expect(row).toContainText("On hold. Someone changed time after this payroll was committed, so it can't print yet.");
        await expect(row.getByRole('button', { name: /^Print check/ })).toHaveCount(0);
        await row.getByRole('link', { name: /^Open the pay run/ }).click();
        await expectOnTimeCheck(page);
      }

      await page.goto('/checks-payments?tab=payments');
      const payment = page.locator('[data-payment-id="5"]').filter({ visible: true }).first();
      await payment.getByRole('button', { name: /preview/i }).first().click();
      const toast = page.getByRole('alert').filter({ hasText: /changed time|Time changed/ }).first();
      await expect(toast).toBeVisible();
      await shot(page, 'tax-payment');
      if (before) return;
      await toast.getByRole('link', { name: 'Open the pay run' }).click();
      await expectOnTimeCheck(page);
    });

    test('someone who can only view the client sees why the register’s check waits', async ({ page }) => {
      await mockApi(page, { admin: false, canWrite: false });
      await page.goto('/checks-payments?tab=register');
      if (before) return;
      const row = page.getByTestId('register-row-payroll_item-3');
      await expect(row).toContainText('On hold. Time clock hours came in after this payroll was committed');
      await expect(row.getByRole('link', { name: /^Open the pay run/ })).toBeVisible();
      await shot(page, 'check-register-view-only');
    });

    test('a refused paycheck says why, and the note at the top loads again', async ({ page }) => {
      if (before) return;
      const state = await mockApi(page, {});
      // Nothing held the payroll when the page opened.
      state.freshness = { ...freshness({}), ...cleared };
      await page.goto('/companies/1/pay-runs/703/checks');
      const preview = page.getByRole('button', { name: /^Preview/ }).filter({ visible: true }).first();
      await expect(page.getByText(/Time confirmed by Orla Fernwood/).filter({ visible: true }).first()).toBeVisible();
      const paused = page.getByText('Printing is paused for this payroll').filter({ visible: true });
      await expect(paused).toHaveCount(0);
      state.freshness = freshness({});
      await preview.click();
      const toast = page.getByRole('alert').filter({ hasText: 'Nothing is wrong with the checks themselves' }).filter({ visible: true }).last();
      await expect(toast).toContainText('Review the hours and mark each worker as already paid or still owed.');
      await expect(toast).not.toContainText('before payment is released');
      await expect(paused.first()).toBeVisible();
      await shot(page, 'paycheck-preview-refused');
      await toast.getByRole('link', { name: 'Review time for this payroll' }).press('Enter');
      await expectOnTimeCheck(page);
    });

    test('a tax payment can’t be marked paid during the hold, and a printed check says to keep the paper', async ({ page }) => {
      if (before) return;
      await mockApi(page, { hold: 'payroll_source_changed', printed: true });
      await page.goto('/checks-payments?tab=register');
      const row = page.getByTestId('register-row-payroll_item-3');
      await expect(row).toContainText("On hold. Someone changed time after this payroll was committed. Keep this paper check and don't hand it out until the hold is cleared.");
      await expect(row).not.toContainText("can't print yet");
      await row.scrollIntoViewIfNeeded();
      await shot(page, 'check-register-printed');

      await page.goto('/checks-payments?tab=payments');
      await page.locator('[data-payment-id="5"]').filter({ visible: true }).first().getByRole('button', { name: /mark paid/i }).first().click();
      await page.getByRole('dialog', { name: 'Confirm payment was issued' }).getByRole('button', { name: 'Confirm Paid' }).click();
      const toast = page.getByRole('alert').filter({ hasText: 'Someone changed time' }).first();
      await expect(toast).toContainText(RECORD_LATER);
      await expect(page.getByRole('dialog')).toHaveCount(0);
      await shot(page, 'mark-paid-refused');
      await toast.getByRole('link', { name: 'Open the pay run' }).press('Enter');
      await expectOnTimeCheck(page);
    });

    test('reissuing a voided check waits for the hold, and says so first', async ({ page }) => {
      if (before) return;
      await mockApi(page, { voided: true });
      await page.goto('/companies/1/pay-runs/703/checks');
      await seen(page, 'button', /^Reissue/).click();
      const dialog = page.getByRole('dialog', { name: 'Reissue Check #5101' });
      await expect(dialog).toContainText("This payroll is on hold. The new check can't be made until the hold is cleared.");
      await dialog.getByLabel(/^Reason/).fill('Damaged check stock');
      await expect(dialog.getByRole('button', { name: 'Reissue Check' })).toBeDisabled();
      await shot(page, 'reissue');
      await dialog.getByRole('link', { name: 'Review time for this payroll' }).press('Enter');
      await expectOnTimeCheck(page);
    });

    test('an Organization Admin who can only view this client is told who can clear it', async ({ page }) => {
      if (before) return;
      await mockApi(page, { canWrite: false });
      await page.goto('/checks-payments?tab=payments');
      await page.locator('[data-payment-id="5"]').filter({ visible: true }).first().getByRole('button', { name: /preview/i }).first().click();
      const toast = page.getByRole('alert').filter({ hasText: 'Time clock hours were recorded' }).first();
      await expect(toast).toContainText('Ask an Organization Admin to open this pay run and choose Review time for this payroll.');
      await expect(toast.getByRole('link')).toHaveText('Open the pay run');
      await shot(page, 'view-only-admin');
    });

    // Changed time holds payment with the rule off too. Nothing here is new then.
    test('with the rule off, each of these screens keeps its old words', async ({ page }) => {
      await mockApi(page, { rule: 'off', hold: 'payroll_source_changed' });
      await page.goto('/companies/1/pay-runs/703/work');
      await expect(timeCheck(page)).toBeVisible();
      await openReplaceCheck(page);
      const dialog = page.getByRole('dialog', { name: 'Replace check (uncashed)' });
      await expect(dialog).toBeVisible();
      await expect(dialog.getByText(/on hold/)).toHaveCount(0);
      await shot(page, 'rule-off-replace-check');

      await page.goto('/companies/1/pay-runs/703/checks');
      await seen(page, 'button', 'More for check #5101 for Quill Moonfield').click();
      await page.getByRole('menuitem', { name: /^Lost check/ }).click();
      const lost = page.getByRole('dialog', { name: /#5101/ });
      await expect(lost).toContainText(`Payment for this payroll is on hold. ${SENTENCES.payroll_source_changed}`);
      await expect(lost.getByRole('link')).toHaveCount(0);
      await shot(page, 'rule-off-lost-check');

      await page.goto('/checks-payments?tab=register');
      const row = page.getByTestId('register-row-payroll_item-3');
      await expect(row.getByRole('button', { name: /^Print check/ })).toBeVisible();
      await expect(row).not.toContainText('On hold');
      await shot(page, 'rule-off-check-register');

      await page.goto('/checks-payments?tab=payments');
      await page.locator('[data-payment-id="5"]').filter({ visible: true }).first().getByRole('button', { name: /preview/i }).first().click();
      const toast = page.getByRole('alert').filter({ hasText: SENTENCES.payroll_source_changed }).first();
      await expect(toast).toBeVisible();
      await expect(toast.getByRole('link')).toHaveCount(0);
      await shot(page, 'rule-off-tax-payment');
    });
  });
}
