import { expect, test } from '@playwright/test';

const company = { id: 7, name: 'Demo data', organization_id: 1, organization_name: 'Demo firm', final_pay_rehearsal_enabled: true, active: true, payroll_environment: 'live', demo: true };
const cutoff = '2026-12-10';
const check = {
  id: 51, assumed_date: '2026-12-03', original_date: '2026-12-05', original_year: 2026, year_change: false,
  date_conflict: true, collisions: [], tax_year_1099: null,
  before: { check_type: 'tax_deposit', payable_to: 'Treasurer of Guam', check_number: '0081', amount: '540.50', created_at: '2026-12-02T16:00:00Z', printed_at: null },
};
const fit = { ...check, link: 'new', pay_period_id: 12, end_date: '2026-11-30' };
const contractor = {
  ...check, id: 52, before: { ...check.before, check_type: 'contractor', payable_to: 'Demo Equipment Maintenance Services', amount: '280.75', check_number: '0082' },
  original_date: '2025-12-30', original_year: 2025, year_change: true, tax_year_1099: 2026,
  collision: 'separate_instrument_required',
  collisions: [{ id: 8, check_number: '82', payee: 'Payroll recipient', end_date: '2026-10-15', net_pay: '670.00', pay_period_id: 9 }],
};
const excluded = { ...check, id: 53, before: { ...check.before, check_type: 'vendor', check_number: null, payable_to: 'Demo Office Supplies' }, exclusion: 'current_package' };
const decision = { assumed_date: '2026-12-05', approve_1099: false, separate_instrument: false, separate_reason: '' };
const separate = { assumed_date: '2026-12-03', approve_1099: true, separate_instrument: true, separate_reason: 'Verified separate check stock' };
const note = 'Checked both entries against the paper register.';
const reason = 'Wrong check selected';
const records = [fit, contractor].map((row, index) => ({
  id: 90 + index, non_employee_check_id: row.id, original_date: row.original_date, assumed_date: index ? separate.assumed_date : decision.assumed_date,
  confirmed_by: 'client', note, created_at: '2026-12-11T02:00:00Z',
  // The day each check was created in Guam (4 PM UTC Dec 2), as execute and the history both send it.
  default_date: '2026-12-03',
}));
// One date changed from the default, one left on it: the same words right after saving and after a reload.
const receiptWords = [['#0081', /Paid Dec 5, 2026 · Recorded/], ['#0082', /Paid Dec 3, 2026 \(assumed: the day the check was created\) · Recorded/]] as const;

for (const width of [1280, 390]) {
  test(`admin catches up and reverses paper checks at ${width}px`, async ({ page }) => {
    const viewport = { width, height: 844 };
    await page.setViewportSize(viewport);
    await page.emulateMedia({ reducedMotion: 'reduce' });
    const writes: unknown[] = [];
    let active: typeof records = [];
    // Catch-ups the server has, reversed ones included (newest first).
    let history: (typeof records[number] & { reversed_at?: string; reversal_reason?: string })[] = [];
    const before = (id: number) => (id === 51 ? fit : contractor).before;
    const listed = (entry: typeof active[number]) => ({
      ...before(entry.non_employee_check_id), id: entry.non_employee_check_id, catch_up: entry, company_id: 7, payment_method: 'check',
      payment_period_type: 'month', line_items: [], print_count: 0, voided: false, check_status: 'paid', caught_up: true,
      list_status: 'paid', issued_outside_app: true, catch_up_history: true,
      payment_date: entry.assumed_date, paid_at: entry.created_at, paid_by_id: 1, paid_by_name: 'Firm admin', created_at: '2026-12-02T16:00:00Z',
    });
    await page.route('**/api/v1/**', async route => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      let json: unknown = {};
      if (path.endsWith('/auth/me')) json = { user: { id: 1, role: 'admin', name: 'Firm admin', company_id: 7, organization_id: 1, capabilities: ['catch_up_checks'] } };
      else if (path.endsWith('/companies')) json = { companies: [company], current_company_id: 7, can_switch_company: false };
      else if (path.endsWith('/companies/7')) json = { company };
      else if (path.endsWith('/payroll_liability_center')) json = { payroll_liability_center: null };
      else if (path.endsWith('/check_register')) json = { rows: [], summary: {} };
      else if (path.endsWith('/non_employee_checks')) json = {
        non_employee_checks: active.map(listed),
        summary: { count: active.length, active_count: active.length, active_amount: 0 },
        pagination: { page: 1, per_page: 25, total_count: active.length, total_pages: 1 },
      };
      else if (/\/non_employee_checks\/\d+$/.test(path)) {
        const entry = active.find(item => path.endsWith(`/non_employee_checks/${item.non_employee_check_id}`));
        if (!entry) return route.fulfill({ status: 404, json: { error: 'Not found' } });
        json = { non_employee_check: listed(entry) };
      }
      else if (path.endsWith('/admin/check_catch_ups')) json = {
        check_catch_ups: [...history].reverse().map(entry => ({ ...entry, payment: before(entry.non_employee_check_id) })),
      };
      else if (path.includes('/admin/check_catch_ups/')) {
        writes.push([request.method(), path.split('/check_catch_ups/')[1], request.headers()['x-company-id'], request.postDataJSON()]);
        if (path.endsWith('/preview')) json = { id: 20, cutoff, rows: [fit, contractor, excluded] };
        else if (path.endsWith('/save_preview')) json = { id: 21, cutoff, rows: [
          { ...fit, decision }, { ...contractor, decision: { ...separate, tax_year_1099: 2026 } },
        ] };
        else if (path.endsWith('/execute')) {
          active = records;
          history = [...records];
          json = { records };
        } else if (path.endsWith('/90/reverse')) {
          active = records.slice(1);
          json = { ...records[0], reversed_at: '2026-12-11T02:05:00Z', reversal_reason: reason };
          history = [json as typeof history[number], records[1]];
        }
      }
      await route.fulfill({ json });
    });

    const capture = async (step: string) => {
      const overflow = await page.evaluate(() => {
        const main = document.querySelector('main')!;
        return Math.max(document.documentElement.scrollWidth - innerWidth, main.scrollWidth - main.clientWidth);
      });
      expect(overflow, step).toBeLessThanOrEqual(0);
      if (process.env.CATCH_UP_EVIDENCE) {
        await page.evaluate(() => {
          window.scrollTo(0, 0);
          document.querySelector('main')!.scrollTop = 0;
        });
        // Desktop scrolls inside main. Extend the capture to show all rows.
        if (width === 1280) {
          const extra = await page.locator('main').evaluate(el => el.scrollHeight - el.clientHeight);
          await page.setViewportSize({ width, height: viewport.height + extra });
        }
        await page.screenshot({ path: `../evidence/pr-check-catch-up-screen/${step}-${width}.png`, fullPage: true, animations: 'disabled' });
        await page.setViewportSize(viewport);
      }
    };
    // Evidence for the history, wording and deep-link fixes, as the person sees it.
    const evidence = async (step: string) => {
      if (process.env.PR_E_EVIDENCE) {
        await page.screenshot({ path: `../docs/evidence/pr-e-catch-up/${step}-${width}.png`, animations: 'disabled' });
      }
      if (process.env.EVIDENCE_DIR) {
        await page.screenshot({ path: `${process.env.EVIDENCE_DIR}/catch-up-${step}-${width}.png`, animations: 'disabled' });
      }
    };
    const button = (name: string) => page.getByRole('button', { name, exact: true });
    const checkFailure = async (action: string, endpoint: string, message: string) => {
      await page.route('**/admin/check_catch_ups/' + endpoint, route =>
        route.fulfill({ status: 422, json: { error: message } }), { times: 1 });
      const submit = button(action);
      await submit.scrollIntoViewIfNeeded();
      const before = await submit.boundingBox();
      await submit.click();
      await expect(page.getByRole('alert').filter({ hasText: message })).toBeVisible();
      expect(await submit.boundingBox()).toEqual(before);
    };
    await page.goto('/checks-payments');
    await page.getByRole('button', { name: 'More' }).click();
    await page.getByRole('menuitem', { name: 'Catch up past payments' }).click();
    await expect(page.getByText('No catch-ups yet.')).toBeVisible();
    await page.getByLabel('Cutoff date (Guam)').fill(cutoff);
    await page.keyboard.press('Tab');
    if (process.env.CATCH_UP_EVIDENCE) {
      console.log(width, await button('Build preview').evaluate(el => ({
        top: el.getBoundingClientRect().top, height: innerHeight,
        gap: document.querySelector('[data-page-header] + div > div')!.getBoundingClientRect().top - document.querySelector('[data-page-header]')!.getBoundingClientRect().bottom,
        nav: [...document.querySelectorAll('[aria-label^="Open navigation"]')].filter(node => node.getClientRects().length).length,
      })));
    }
    await capture('cutoff');
    await button('Build preview').press('Enter');
    await expect(page.getByRole('heading', { name: /2 of 3/ })).toBeFocused();
    await button('Select all').click();
    await expect(button('Save selection')).toBeDisabled();
    await page.getByLabel('Paid date for #0081').fill(decision.assumed_date);
    await page.getByLabel(/Approve 2026/).check();
    await page.getByLabel('This is a separate check').check();
    await page.getByLabel('Reason for separate check').fill(separate.separate_reason);
    await expect(page.getByText(/2 of 2 selected · \$821.25/)).toBeVisible();
    await expect(page.getByText('In a current print package.')).toBeVisible();
    await capture('review');
    const wording = page.getByText(/Each paid date starts as the day the check was created in Guam. Change it to the day the check was actually paid/);
    await expect(wording).toBeVisible();
    await wording.scrollIntoViewIfNeeded();
    await evidence('1-review-wording');
    await checkFailure('Save selection', 'save_preview', 'Only the proposed FIT payroll can be linked.');
    await capture('review-error');
    await button('Save selection').click();
    await expect(page.getByRole('heading', { name: /3 of 3/ })).toBeFocused();
    await page.getByLabel('Who confirmed?').selectOption('client');
    await page.getByLabel(/Confirmation note/).fill(note);
    await capture('confirm');
    await checkFailure('Mark as paid', 'execute', 'The selection could not be recorded. Try again.');
    await capture('confirm-error');
    await button('Mark as paid').click();
    await expect(page.getByRole('heading', { name: 'Recorded 2 payments as paid' })).toBeFocused();
    await expect(page.getByText(/Confirmed by Client/)).toHaveCount(2);
    await expect(page.getByRole('link', { name: /#0081/ })).toHaveAttribute('href', '/checks-payments?tab=payments&payment=51');
    await expect(page.getByText('No earlier catch-ups yet.')).toBeVisible();
    for (const [number, words] of receiptWords) await expect(page.getByRole('listitem').filter({ hasText: number })).toContainText(words);
    await expect(page.getByText(/Date recorded/)).toHaveCount(0);
    await capture('results');
    await page.reload();
    await expect(button('Reverse catch-up')).toHaveCount(2);
    for (const [number, words] of receiptWords) await expect(page.getByRole('listitem').filter({ hasText: number })).toContainText(words);
    const reverse = page.getByRole('listitem').filter({ hasText: '#0081' }).getByRole('button', { name: 'Reverse catch-up' });
    await reverse.press('Enter');
    await expect(page.getByLabel(/Reversal reason/)).toBeFocused();
    await button('Cancel').press('Enter');
    await expect(reverse).toBeFocused();
    await reverse.click();
    await page.getByLabel(/Reversal reason/).fill(reason);
    await capture('reverse');
    await checkFailure('Confirm reversal', '90/reverse', 'The reversal could not be recorded. Try again.');
    await capture('reverse-error');
    await button('Confirm reversal').click();
    await expect(page.getByText(/Reversed Dec 11, 2026/)).toBeVisible();
    await expect(button('Reverse catch-up')).toHaveCount(1);
    await capture('reversed');

    // A reload keeps the reversal in the history, marked Reversed.
    await page.reload();
    await expect(page.getByText(/Reversed catch-ups stay listed/)).toBeVisible();
    const reversedItem = page.getByRole('listitem').filter({ hasText: '#0081' });
    await expect(reversedItem.getByText('Reversed', { exact: true })).toBeVisible();
    await expect(reversedItem.getByText(`Reversed Dec 11, 2026 · ${reason}`)).toBeVisible();
    await expect(button('Reverse catch-up')).toHaveCount(1);
    await reversedItem.scrollIntoViewIfNeeded();
    await evidence('2-history-after-reload');

    // The payment link lands on the payment, which names the same confirmer.
    await page.getByRole('link', { name: /#0082/ }).click();
    await expect(page).toHaveURL(/\/checks-payments\?tab=payments&payment=52$/);
    const row = page.locator('[data-linked-payment]');
    await expect(row).toHaveAttribute('data-payment-id', '52');
    await expect(row).toBeInViewport();
    // The row opens expanded: who recorded it, and who confirmed it.
    await expect(row.getByText(/Confirmed by Client through Catch up past payments/)).toBeVisible();
    await expect(row.getByText(/^Firm admin, /)).toBeVisible();
    // Issued outside the app and kept for its catch-up history: no Mark Printed, and Void instead of Delete.
    await expect(row.getByRole('button', { name: 'Mark Printed' })).toHaveCount(0);
    await expect(row.getByRole('button', { name: 'Delete payment' })).toHaveCount(0);
    await expect(row.getByRole('button', { name: 'Void', exact: true })).toBeVisible();
    const banner = row;
    // It lands below the sticky bars, not under them.
    const covered = await page.evaluate(() => Math.max(0, ...[...document.querySelectorAll('[data-app-top-bar], [data-page-header]')]
      .filter(bar => getComputedStyle(bar).position === 'sticky').map(bar => bar.getBoundingClientRect().bottom)));
    expect((await banner.boundingBox())!.y).toBeGreaterThanOrEqual(covered);
    await evidence('3-deep-link-lands-on-payment');
    expect(writes).toEqual([
      ['POST', 'preview', '7', { cutoff }],
      ['POST', 'save_preview', '7', { preview_id: 20, selections: [{ id: 51, ...decision, pay_period_id: 12 }, { id: 52, ...separate }] }],
      ['POST', 'execute', '7', { preview_id: 21, confirmed_by: 'client', note }],
      ['POST', '90/reverse', '7', { reason }],
    ]);
  });
}
