import { expect, test, type Page } from '@playwright/test';
import { twoPagePdf } from './fixtures/synthetic-pdf';

// Who opened, saved or printed a pay run's files. Every name and number here is made up.
const item = { id: 3, employee_id: 7, employee_name: 'Casey Example', company_id: 1, employment_type: 'hourly', pay_rate: 10,
  hours_worked: 40, overtime_hours: 0, gross_pay: 400, net_pay: 360, total_deductions: 40, withholding_tax: 20,
  check_number: '1001', check_status: 'prepared', effective_payment_delivery_method: 'paper_check' };
const payPeriod = { id: 2, company_id: 1, start_date: '2026-10-16', end_date: '2026-10-31', pay_date: '2026-11-15', status: 'committed',
  cycle: 'regular', run_purpose: 'regular', payroll_items: [item] };
const statement = { id: 3, employee_id: 7, employee_name: 'Casey Example', gross_pay: 400, total_deductions: 40, net_pay: 360,
  payment_delivery_method: 'paper_check', statement_only: false };
const savedRun = { id: 41, pay_period_id: 2, status: 'prepared', check_stock_type: 'bottom_check', printer_profile_id: 8,
  printer_profile_name: 'Front Desk Printer', printer_profile_lock_version: 0, calibration_digest: 'b'.repeat(64), starting_slot: 1, selected_count: 1,
  manifest: [{ key: 'payroll_item:3', source_type: 'payroll_item', source_id: 3, check_number: '1001', payee: 'Casey Example', amount: '360.00' }],
  filename: 'checks.pdf', sha256: 'a'.repeat(64), byte_size: 100, generated_at: '2026-11-13T20:40:00Z', confirmed_at: null, created_by_id: 1,
  created_by_name: 'Dana Example', confirmed_by_id: null, confirmed_by_name: null, confirmation_state: 'prepared', confirmation_issue: null };

interface Entry { id: number; at: string; who: string; by_client: boolean; purpose: string | null; group: string; file: string }
const row = (id: number, purpose: string | null, at: string, extra: Partial<Entry> = {}): Entry => ({
  id, at, who: 'Dana Example', by_client: false, purpose, group: 'checks', file: 'Checks file #1 (12 checks)', ...extra });
const made = row(1, 'made', '2026-11-13T20:40:00Z');
const saved = row(2, 'save', '2026-11-13T20:44:00Z');
const printed = row(3, 'print', '2026-11-13T20:45:00Z');
const stubs = row(4, 'print', '2026-11-13T21:10:00Z', { group: 'stubs', file: 'Pay stubs (12 people)', who: 'Riley Example-Longsurname' });
const older = row(5, null, '2026-11-13T20:30:00Z', { group: 'stubs', file: 'Pay stub for Casey Example' });
const client = row(6, null, '2026-11-13T22:00:00Z', { group: 'stubs', file: 'Pay stub for Casey Example', who: 'Morgan Client', by_client: true });
const none = { entries: [], more: false, checks: null, stubs: null, unmatched_older_files: false, voided_run_file: false };
const latest = (values: object) => ({ made: null, saved: null, print: null, opened: null, unsure: false, ...values });
const full = { ...none, entries: [client, stubs, printed, saved, made, older], checks: latest({ made, saved, print: printed }), stubs: latest({ print: stubs, unsure: true }) };

interface Seen { files: string[]; follow: unknown[] }

async function openPaychecks(page: Page, history: object | (() => object), { failRecord = false, readOnly = false } = {}): Promise<Seen> {
  const seen: Seen = { files: [], follow: [] };
  const pdf = { status: 200, contentType: 'application/pdf', headers: { 'X-File-Record': '900', 'Access-Control-Expose-Headers': 'X-File-Record', 'Access-Control-Allow-Origin': '*' }, body: twoPagePdf() };
  await page.context().route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const path = url.pathname.replace(/^.*\/api\/v1/, '');
    if (path.endsWith('/pdf') || path.endsWith('/batch_pdf') || path.endsWith('/check')) {
      seen.files.push(`${path} ${url.searchParams.get('purpose')}`);
      return route.fulfill(pdf);
    }
    if (path === '/admin/print_history') {
      seen.follow.push(route.request().postDataJSON());
      return failRecord ? route.abort() : route.fulfill({ status: 204 });
    }
    let body: unknown = { data: [], meta: { total_pages: 1 } };
    let status = 200;
    if (path.endsWith('/comparison') || path.endsWith('/cable_ticket')) { status = 404; body = { error: 'Not in this example' }; }
    else if (path.endsWith('/auth/me')) body = { user: { id: 1, name: 'Dana Example', email: 'dana@example.test', role: 'admin', company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations'] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Synthetic Payroll', active: true, payroll_environment: 'live', ...(readOnly ? { workspace_can_write: false } : {}) }], current_company_id: 1, can_switch_company: false };
    else if (path.endsWith('/companies/1')) body = { company: { id: 1, name: 'Synthetic Payroll', check_stock_type: 'bottom_check' } };
    else if (path === '/admin/pay_periods/2') body = { pay_period: payPeriod };
    else if (path.endsWith('/print_history')) body = { print_history: typeof history === 'function' ? history() : history };
    else if (path.endsWith('/check_print_queue')) body = { items: [{ key: 'payroll_item:3', source_type: 'payroll_item', source_id: 3, check_number: '1001', payee: 'Casey Example', amount: 360, kind: 'employee', kind_label: 'Employee', status: 'prepared', print_count: 0, eligible: true, disabled_reason: null }],
      meta: { total: 1, eligible: 1, unprinted: 0, prepared: 1, printed: 0, voided: 0, check_stock_type: 'bottom_check', next_check_number: 1002, slot_count: 1, printer_profile: { id: 8, name: 'Front Desk Printer', check_stock_type: 'bottom_check', lock_version: 0, updated_at: '2026-11-01T00:00:00Z' } } };
    else if (path.endsWith('/source_freshness')) body = { source_freshness: { applies: false, release_allowed: true } };
    else if (path.endsWith('/check_print_runs')) body = { check_print_runs: [savedRun] };
    else if (path.endsWith('/check_print_generations/active')) body = { check_print_generation: null };
    else if (path.endsWith('/printer_profiles')) body = { printer_profiles: [{ id: 8, name: 'Front Desk Printer', check_stock_type: 'bottom_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {}, lock_version: 0, selected_for_current_user: true }], selections: [], active_printer_profile_id: 8 };
    else if (path.endsWith('/checks')) body = { checks: [], direct_deposit_items: [], earnings_statement_items: [statement], meta: { total: 0, prepared: 0, unprinted: 0, printed: 0, delivered: 0, voided: 0, check_stock_type: 'bottom_check' } };
    else if (path.endsWith('/non_employee_checks')) body = { non_employee_checks: [] };
    else if (path.endsWith('/supplemental_pay_periods')) body = { supplemental_pay_periods: [] };
    else if (path.endsWith('/payroll_field_inputs')) body = { payroll_field_inputs: { fields: [], assignments: [] } };
    return route.fulfill({ status, json: body });
  });
  // Times show the year once it isn't this year.
  await page.clock.install({ time: new Date('2026-11-20T00:00:00Z') });
  await page.goto('/companies/1/pay-runs/2/checks');
  await expect(page.getByRole('heading', { name: 'Checks and direct deposit', exact: true })).toBeVisible();
  return seen;
}

const shot = async (page: Page, name: string): Promise<void> => {
  if (process.env.PRINT_HISTORY_SHOTS) await page.screenshot({ path: `${process.env.PRINT_HISTORY_SHOTS}/${name}.png` });
};

for (const width of [390, 1280]) {
  test.describe(`${width}px`, () => {
    test.use({ viewport: { width, height: 900 } });

    test('says who saved and printed the checks, and lists the rest from the keyboard', async ({ page }) => {
      await openPaychecks(page, full);
      const heading = page.getByRole('heading', { name: 'Checks and direct deposit', exact: true });
      await expect(page.getByText('Checks file #1 (12 checks) saved Nov 14, 6:44 AM by Dana Example. Print window opened 6:45 AM.')).toBeVisible();
      await expect(page.getByText('Pay stubs (12 people): print window opened Nov 14, 7:10 AM by Riley Example-Longsurname.')).toBeVisible();
      await heading.scrollIntoViewIfNeeded();
      await shot(page, `${width}-line`);

      const summary = page.locator('summary', { hasText: 'Print history' });
      await summary.focus();
      await page.keyboard.press('Enter');
      const rows = page.getByRole('list', { name: 'Print history' }).getByRole('listitem');
      await expect(rows).toHaveCount(6);
      await expect(rows.nth(0)).toContainText('Morgan Client (client)');
      await expect(rows.nth(5)).toContainText('File opened');
      expect((await summary.boundingBox())!.height).toBeGreaterThanOrEqual(44);
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
      await rows.nth(0).scrollIntoViewIfNeeded();
      await shot(page, `${width}-list`);
    });

    test('says when nothing was printed or saved yet', async ({ page }) => {
      await openPaychecks(page, none);
      await expect(page.getByText('Nothing printed or saved yet.')).toBeVisible();
      await expect(page.locator('summary', { hasText: 'Print history' })).toHaveCount(0);
      await shot(page, `${width}-nothing-yet`);
    });

    test('shows the history to someone who can only look', async ({ page }) => {
      await openPaychecks(page, full, { readOnly: true });
      await expect(page.getByRole('button', { name: 'Print checks' })).toHaveCount(0);
      await expect(page.getByText(/^Checks file #1 \(12 checks\) saved/)).toBeVisible();
      await expect(page.locator('summary', { hasText: 'Print history' })).toBeVisible();
    });
  });
}

test('the check window says view, print and save, and the line updates', async ({ page }) => {
  let history: object = none;
  const seen = await openPaychecks(page, () => history);
  await expect(page.getByText('Nothing printed or saved yet.')).toBeVisible();
  await page.getByRole('button', { name: 'Print checks' }).first().click();
  const dialog = page.getByRole('dialog', { name: 'Print checks' });
  await expect(dialog.getByText('Saved checks verified')).toBeVisible();

  history = full;
  const popup = page.waitForEvent('popup');
  await dialog.getByRole('button', { name: 'Open saved PDF to print' }).click();
  await popup;
  await expect.poll(() => seen.files.length).toBe(2);
  const download = page.waitForEvent('download');
  await dialog.getByRole('button', { name: 'Download', exact: true }).click();
  await download;

  expect(seen.files).toEqual(['/admin/check_print_runs/41/pdf view', '/admin/check_print_runs/41/pdf print', '/admin/check_print_runs/41/pdf save']);
  await page.keyboard.press('Escape');
  await expect(page.getByText(/^Checks file #1 \(12 checks\) saved/)).toBeVisible();
});

test('stubs go to a window opened on the click, and printing works when recording fails', async ({ page }) => {
  const viewed = row(7, 'view', '2026-11-13T21:10:00Z', { group: 'stubs', file: 'Pay stub for Casey Example' });
  const seen = await openPaychecks(page, { ...none, entries: [viewed], stubs: latest({ opened: viewed }) }, { failRecord: true });
  const stubsList = page.getByRole('listitem', { name: 'Pay stub for Casey Example' });

  // This browser saves a PDF instead of showing it, so the file reaching the new window arrives as a download.
  // Listened for as soon as the window opens: it can arrive before the click finishes.
  const opened = page.waitForEvent('popup').then(async (target) => ({ target, file: await target.waitForEvent('download') }));
  await stubsList.getByRole('button', { name: 'More for Casey Example' }).click();
  await page.getByRole('menuitem', { name: 'Print stub' }).click();
  const { target: printWindow, file } = await opened;
  expect(await file.createReadStream()).toBeTruthy();
  await expect(printWindow.getByText('Open it from your downloads to print it')).toBeVisible();
  await printWindow.close();

  await stubsList.getByRole('button', { name: 'View stub', exact: true }).click();
  const preview = page.getByRole('dialog', { name: /Pay stub/ });
  await expect(preview.getByLabel('Page 1 preview')).toHaveAttribute('aria-hidden', 'false');
  const popup = page.waitForEvent('popup');
  await preview.getByRole('button', { name: 'Open to print' }).click();
  await popup;
  await expect.poll(() => seen.follow).toEqual([{ file_record: 900, purpose: 'print' }]);

  expect(seen.files).toEqual(['/admin/pay_stubs/batch_pdf print', '/admin/pay_stubs/batch_pdf view']);
  await expect(page.getByRole('alert')).toHaveCount(0);
  // The print window opened but its record didn't save, so the line says only what was recorded.
  await page.keyboard.press('Escape');
  await expect(page.getByText('Pay stub for Casey Example opened Nov 14, 7:10 AM by Dana Example. No print window recorded.')).toBeVisible();
});

test('says when the browser blocks the print window, and records no print', async ({ page }) => {
  await page.addInitScript(() => { window.open = () => null; });
  const seen = await openPaychecks(page, none);
  await page.getByRole('listitem', { name: 'Pay stub for Casey Example' }).getByRole('button', { name: 'View stub', exact: true }).click();
  const preview = page.getByRole('dialog', { name: /Pay stub/ });
  await expect(preview.getByLabel('Page 1 preview')).toHaveAttribute('aria-hidden', 'false');
  await preview.getByRole('button', { name: 'Open to print' }).click();

  await expect(preview.getByRole('alert')).toContainText('Your browser blocked the print window.');
  expect(seen.follow).toEqual([]);
});
