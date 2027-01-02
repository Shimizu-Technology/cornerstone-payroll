import { expect, test, type Page, type Route } from '@playwright/test';
import { twoPagePdf } from './fixtures/synthetic-pdf';

// W-F payment hold rule (design TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21,
// section 4): the print dialog, the pay run's time check and the confirm
// dialog, at phone and desktop widths, against a mocked API with made-up
// people. Set EVIDENCE_DIR to also save the screenshots.
const evidenceDir = process.env.EVIDENCE_DIR;
const harnessModule = '/e2e/fixtures/payroll-hold-harness.tsx';

const UNCONFIRMED = "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. An Organization Admin needs to check whether those hours were already paid before payment is released.";
const MISSING_SEAL = "This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. Admins can't clear this one.";
const UNSEALED = 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.';

type Role = 'org_admin' | 'staff';

const users: Record<Role, unknown> = {
  org_admin: {
    id: 1, role: 'org_admin', name: 'Orla Fernwood', company_id: 1, organization_id: 1, assigned_company_ids: [1],
    capabilities: ['payroll_operations', 'use_printer_profiles', 'approve_late_time_correction', 'confirm_payroll_time_source'],
  },
  staff: {
    id: 2, role: 'manager', name: 'Milo Brackwater', company_id: 1, organization_id: 1, assigned_company_ids: [1],
    capabilities: ['payroll_operations', 'use_printer_profiles'],
  },
};

const printerProfile = {
  id: 8, organization_id: 1, name: 'Payroll Room Printer', description: null, notes: null, check_stock_type: 'bottom_check',
  check_offset_x: 0, check_offset_y: 0, check_layout_config: {}, is_default: true, created_by_id: 1, created_by_name: 'Orla Fernwood',
  updated_by_id: 1, updated_by_name: 'Orla Fernwood', selection_count: 1, selected_for_current_user: true, lock_version: 1,
  created_at: '2026-11-01T00:00:00Z', updated_at: '2026-11-01T00:00:00Z',
};

function paycheck(id: number, payee: string, reason: string | null, holdCode: string | null = null) {
  return {
    key: `payroll_item:${id}`, source_type: 'payroll_item', source_id: id, check_number: String(5100 + id), payee, amount: 612.4 + id,
    kind: 'employee', kind_label: 'Employee check', status: 'unprinted', print_count: 0, printed_at: null, prepared_at: null,
    eligible: reason === null, disabled_reason: reason, hold_code: holdCode,
  };
}

// The print queue sends hold_code next to each held paycheck's sentence.
function queueWith(reason: string | null, holdCode: string | null) {
  const items = [
    paycheck(1, 'Quill Moonfield', reason, holdCode),
    paycheck(2, 'Zephyr Ashgrove', reason, holdCode),
    { ...paycheck(3, 'Juniper Tidewell Lantern Supply', reason, holdCode), key: 'non_employee_check:3', source_type: 'non_employee_check', kind: 'non_employee', kind_label: 'Non-employee check' },
  ];
  return {
    items,
    meta: {
      total: 3, eligible: items.filter(item => item.eligible).length, unprinted: 3, prepared: 0, printed: 0, voided: 0, check_stock_type: 'bottom_check', next_check_number: 5200, slot_count: 1,
      printer_profile: { id: 8, name: 'Payroll Room Printer', check_stock_type: 'bottom_check', lock_version: 1, updated_at: '2026-11-01T00:00:00Z' },
    },
  };
}

const base = {
  hold_rule: 'on',
  applies: true, state: 'unsealed', stage: 'commit', stage_label: 'commit', commit_allowed: false, release_allowed: false,
  disposition_allowed: false, confirm_allowed: false, original_payday_passed: false, expected_source_digest: 'c'.repeat(64),
  today: '2026-11-20', latest_deliver_by: '2026-12-04', paying_paths: [{ key: 'next_regular_payroll', label: 'Next regular payroll' }],
  eligible_target_pay_periods: [], changes: [], dispositions: [], confirmation_workers: [], confirmation: null,
  accepted_corrections_awaiting_delivery: [], awaiting_delivery_count: 0,
};
const unconfirmed = {
  ...base, code: 'payroll_source_unconfirmed', message: UNCONFIRMED, confirm_allowed: true,
  confirmation_workers: [
    { employee_id: 3, employee_name: 'Quill Moonfield', work_dates: ['2026-11-03', '2026-11-04', '2026-11-05', '2026-11-06'], clocked_hours: '31.75',
      shift_statuses: { needs_review: 1, approved: 3 }, on_this_payroll: true, paid_hours: '80.0', entry_count: 9 },
    { employee_id: 8, employee_name: 'Zephyr Ashgrove-Montgomery Wilder', work_dates: ['2026-11-12'], clocked_hours: '6.5',
      shift_statuses: { pending: 1 }, on_this_payroll: false, paid_hours: '0.0', entry_count: 2 },
  ],
};
const confirmation = {
  confirmed_at: '2026-11-20T02:00:00Z', confirmed_by_name: 'Orla Fernwood',
  reason: 'Checked the paper timesheets entered for both workers; Zephyr was left off.', worker_decisions: [],
};
const confirmed = {
  ...base, state: 'confirmed', code: null, stage: 'release_confirmation', stage_label: 'time confirmation', release_allowed: true,
  message: "Time for this payroll was confirmed and hasn't changed since.", confirmation,
};
const missingSeal = { ...base, code: 'payroll_source_missing_seal', message: MISSING_SEAL };
const offUnsealed = { ...base, hold_rule: 'off', code: 'payroll_source_unsealed', message: UNSEALED };

async function json(route: Route, body: unknown, status = 200): Promise<void> {
  await route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

// Every API call is mocked. `freshness` is what the pay run's time check
// returns until a confirmation succeeds, then `afterConfirm`.
async function mockApi(page: Page, role: Role, options: { queue?: unknown; freshness?: unknown; afterConfirm?: unknown } = {}) {
  const confirmations: unknown[] = [];
  let current = options.freshness ?? unconfirmed;
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname;
    if (path.endsWith('/auth/me')) return json(route, { user: users[role] });
    if (path.endsWith('/companies')) return json(route, { companies: [{ id: 1, name: 'Harbor Finch Demo', active: true }], can_switch_company: false, current_company_id: 1 });
    if (path.endsWith('/pay_periods/703/check_print_queue')) return json(route, options.queue ?? queueWith(UNCONFIRMED, 'payroll_source_unconfirmed'));
    if (path.endsWith('/pay_periods/703/check_print_runs')) return json(route, { check_print_runs: [] });
    if (path.endsWith('/pay_periods/703/check_print_generations/active')) return json(route, { check_print_generation: null });
    if (path.endsWith('/admin/printer_profiles')) return json(route, { printer_profiles: [printerProfile], selections: [], active_printer_profile_id: 8 });
    if (path.endsWith('/pay_periods/703/source_freshness/confirmation') && request.method() === 'POST') {
      confirmations.push(request.postDataJSON());
      current = options.afterConfirm ?? confirmed;
      return json(route, { confirmation_id: 11, replayed: false, source_freshness: current });
    }
    if (path.endsWith('/pay_periods/703/source_freshness')) return json(route, { source_freshness: current });
    return json(route, {}, 404);
  });
  return confirmations;
}

async function mount(page: Page, view: 'print' | 'payrun'): Promise<void> {
  await page.goto('/');
  await page.addScriptTag({ type: 'module', content: `import { mountPayrollHoldHarness } from '${harnessModule}'; mountPayrollHoldHarness('${view}');` });
  if (view === 'payrun') {
    // Cover the app behind the harness, so the screenshot is the pay run only.
    await page.addStyleTag({ content: '[data-testid="payroll-hold-harness-root"]{position:fixed;inset:0;z-index:40;overflow:auto;background:white}' });
  }
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => {
    const scrollers = [document.documentElement, ...document.querySelectorAll<HTMLElement>('[role="dialog"], [data-testid="payroll-hold-harness-root"]')];
    return scrollers.map((element) => element.scrollWidth - element.clientWidth);
  });
  for (const extra of overflow) expect(extra).toBeLessThanOrEqual(0);
}

async function snap(page: Page, name: string, width: number): Promise<void> {
  if (!evidenceDir) return;
  // Let a dialog finish fading in.
  await page.waitForTimeout(250);
  await page.screenshot({ path: `${evidenceDir}/${name}-${width}.png`, fullPage: false });
}

for (const width of [390, 1280]) {
  test.describe(`W-F hold rule at ${width} px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
    });

    test('print dialog: an Organization Admin is sent to review the time', async ({ page }) => {
      await mockApi(page, 'org_admin');
      await mount(page, 'print');
      const dialog = page.getByRole('dialog', { name: 'Print checks' });
      const banner = dialog.getByRole('alert', { name: 'Printing is paused for this payroll' });
      await expect(banner).toContainText('Someone needs to check whether those hours were already paid.');
      await expect(banner).toContainText('Review the hours and mark each worker as already paid or still owed. It takes your second sign-in step.');
      await expect(banner).toContainText('Other checks on this pay run wait as well, because the print file covers the whole pay run.');
      await expect(banner).not.toContainText("Payroll's note");
      const review = banner.getByRole('link', { name: 'Review time for this payroll' });
      await expect(review).toHaveAttribute('href', '/companies/1/pay-runs/703/work#payroll-source-freshness');
      await expect(review).toBeVisible();
      // Uniform buttons: the same height as the dialog's own actions.
      const generate = dialog.getByRole('button', { name: 'Get checks ready' });
      // Measured once the dialog has settled (it fades and scales in).
      await expect.poll(async () => (await review.boundingBox())!.height - (await generate.boundingBox())!.height).toBe(0);
      await expectNoSidewaysScroll(page);
      await snap(page, 'print-dialog-unconfirmed-org-admin', width);
    });

    test('print dialog: other staff are told who can clear it', async ({ page }) => {
      await mockApi(page, 'staff');
      await mount(page, 'print');
      const banner = page.getByRole('dialog', { name: 'Print checks' }).getByRole('alert', { name: 'Printing is paused for this payroll' });
      await expect(banner).toContainText("Ask an Organization Admin to open this pay run and choose Review time for this payroll. Don't write replacement checks by hand: the hours could be paid twice.");
      await expect(banner.getByRole('link', { name: 'Open the pay run' })).toBeVisible();
      await expect(banner.getByRole('link', { name: 'Review time for this payroll' })).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      await snap(page, 'print-dialog-unconfirmed-staff', width);
    });

    test('print dialog: a missing time record goes to support', async ({ page }) => {
      await mockApi(page, 'org_admin', { queue: queueWith(MISSING_SEAL, 'payroll_source_missing_seal'), freshness: missingSeal });
      await mount(page, 'print');
      const banner = page.getByRole('dialog', { name: 'Print checks' }).getByRole('alert', { name: 'Printing is paused for this payroll' });
      await expect(banner).toContainText("Contact support with this pay run's pay date. Admins can't clear this one.");
      await expect(banner.getByRole('link')).toHaveText('Open the pay run');
      await expectNoSidewaysScroll(page);
      await snap(page, 'print-dialog-missing-seal', width);
    });

    test('print dialog: with the rule off, today’s hold words stay', async ({ page }) => {
      await mockApi(page, 'org_admin', { queue: queueWith(UNSEALED, 'payroll_source_unsealed'), freshness: offUnsealed });
      await mount(page, 'print');
      const dialog = page.getByRole('dialog', { name: 'Print checks' });
      await expect(dialog.getByRole('alert', { name: 'Printing is paused: payment is on hold for 2 paychecks' })).toBeVisible();
      await expect(dialog.getByText('Printing is paused for this payroll')).toHaveCount(0);
      await expect(dialog.getByRole('link', { name: 'Review time for this payroll' })).toHaveCount(0);
    });

    test('print dialog: a vendor-only queue explains the legacy hold', async ({ page }) => {
      const queue = queueWith(UNSEALED, 'payroll_source_unsealed');
      queue.items = queue.items.filter(item => item.source_type === 'non_employee_check');
      queue.meta.total = 1;
      await mockApi(page, 'org_admin', { queue, freshness: offUnsealed });

      await mount(page, 'print');

      const dialog = page.getByRole('dialog', { name: 'Print checks' });
      const banner = dialog.getByRole('alert', { name: 'Printing is paused for this payroll' });
      await expect(banner).toContainText("these checks can't be printed yet");
      await expect(dialog.getByText('Juniper Tidewell Lantern Supply')).toBeVisible();
      await expect(dialog.getByRole('button', { name: 'Get checks ready' })).toBeDisabled();
    });

    test('saved package: a hold added after preview refuses printing and closes the preview', async ({ page }) => {
      await mockApi(page, 'org_admin', { freshness: confirmed, queue: queueWith(null, null) });
      const pdf = twoPagePdf();
      await page.route('**/pay_periods/703/check_print_runs', route => json(route, { check_print_runs: [{
        id: 42, pay_period_id: 703, status: 'confirmed', confirmation_state: 'confirmed', check_stock_type: 'bottom_check',
        printer_profile_id: printerProfile.id, printer_profile_name: printerProfile.name, printer_profile_lock_version: 1,
        calibration_digest: 'a'.repeat(64), starting_slot: 1, selected_count: 1, filename: 'checks.pdf',
        generated_at: '2026-11-20T00:00:00Z', confirmed_at: '2026-11-20T01:00:00Z', confirmation_issue: null,
        created_by_id: 1, created_by_name: 'Orla Fernwood', confirmed_by_id: 1, confirmed_by_name: 'Orla Fernwood',
        sha256: 'b'.repeat(64), byte_size: pdf.length,
        manifest: [{ key: 'payroll_item:1', source_type: 'payroll_item', source_id: 1, check_number: '5101', payee: 'Quill Moonfield', amount: '613.40' }],
      }] }));
      let pdfReads = 0;
      await page.route('**/check_print_runs/42/pdf**', route => {
        pdfReads += 1;
        return pdfReads === 1 ? route.fulfill({ contentType: 'application/pdf', body: pdf }) : json(route, { error: UNCONFIRMED }, 409);
      });

      await mount(page, 'print');
      const dialog = page.getByRole('dialog', { name: 'Print checks' });
      await dialog.getByRole('button', { name: 'Enlarge' }).click();
      const preview = page.getByRole('dialog', { name: 'Review saved checks #42' });
      await preview.getByRole('button', { name: 'Open saved PDF to print' }).click();

      await expect(preview).toBeHidden();
      await expect(dialog.getByText(UNCONFIRMED, { exact: false })).toBeVisible();
      await expect(dialog.getByRole('button', { name: 'Open saved PDF to print' })).toBeDisabled();
      expect(pdfReads).toBe(2);
      await expect.poll(() => page.context().pages().length).toBe(1);
      await expectNoSidewaysScroll(page);
      await snap(page, 'saved-package-release-refused', width);
    });

    test('pay run: an Organization Admin confirms the time, then printing can resume', async ({ page }) => {
      const confirmations = await mockApi(page, 'org_admin');
      await mount(page, 'payrun');
      const hold = page.getByRole('alert').filter({ hasText: 'Printing is paused for this payroll' });
      await expect(hold).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, 'pay-run-unconfirmed-org-admin', width);

      await hold.getByRole('button', { name: 'Review time for this payroll' }).click();
      const dialog = page.getByRole('dialog', { name: 'Were these hours already paid?' });
      await expect(dialog.getByText('Review status: Needs review, Approved (3)')).toBeVisible();
      await expect(dialog.getByText('This payroll paid: Not on this payroll')).toBeVisible();
      await expectNoSidewaysScroll(page);
      await snap(page, 'confirm-dialog', width);

      await dialog.getByRole('radiogroup', { name: 'Quill Moonfield' }).getByRole('radio', { name: 'Already paid in this payroll' }).check();
      await dialog.getByRole('radiogroup', { name: 'Zephyr Ashgrove-Montgomery Wilder' }).getByRole('radio', { name: 'Already paid in this payroll' }).check();
      await dialog.getByLabel("Why you're sure").fill('Checked the paper timesheets entered for both workers.');
      const confirm = dialog.getByRole('button', { name: 'Confirm time' });
      const cancel = dialog.getByRole('button', { name: 'Cancel' });
      // Uniform buttons: the two actions share a height.
      await expect.poll(async () => (await confirm.boundingBox())!.height - (await cancel.boundingBox())!.height).toBe(0);
      await confirm.click();

      await expect(dialog).toBeHidden();
      await expect(page.getByText('Time confirmed. You can print these checks.')).toBeVisible();
      await expect(page.getByText(/Time confirmed by Orla Fernwood on Nov 20, 2026\. Reason: Checked the paper timesheets/)).toBeVisible();
      expect(confirmations).toHaveLength(1);
      expect(confirmations[0]).toMatchObject({
        expected_source_digest: 'c'.repeat(64),
        decisions: [{ employee_id: 3, decision: 'already_paid' }, { employee_id: 8, decision: 'already_paid' }],
      });
      await expectNoSidewaysScroll(page);
      await snap(page, 'pay-run-confirmed', width);
    });

    test('pay run: other staff see who can confirm, and no action', async ({ page }) => {
      await mockApi(page, 'staff');
      await mount(page, 'payrun');
      const hold = page.getByRole('alert').filter({ hasText: 'Printing is paused for this payroll' });
      await expect(hold).toContainText('Ask an Organization Admin to open this pay run and choose Review time for this payroll.');
      await expect(hold.getByRole('button')).toHaveCount(0);
      await expectNoSidewaysScroll(page);
      await snap(page, 'pay-run-unconfirmed-staff', width);
    });
  });
}
