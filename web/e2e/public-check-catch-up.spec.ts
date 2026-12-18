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
}));

for (const width of [1280, 390]) {
  test(`admin catches up and reverses paper checks at ${width}px`, async ({ page }) => {
    const viewport = { width, height: 844 };
    await page.setViewportSize(viewport);
    await page.emulateMedia({ reducedMotion: 'reduce' });
    const writes: unknown[] = [];
    let active: typeof records = [];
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
        non_employee_checks: active.map(entry => ({ ...(entry.id === 90 ? fit : contractor).before, id: entry.non_employee_check_id, catch_up: entry })),
      };
      else if (path.includes('/admin/check_catch_ups/')) {
        writes.push([request.method(), path.split('/check_catch_ups/')[1], request.headers()['x-company-id'], request.postDataJSON()]);
        if (path.endsWith('/preview')) json = { id: 20, cutoff, rows: [fit, contractor, excluded] };
        else if (path.endsWith('/save_preview')) json = { id: 21, cutoff, rows: [
          { ...fit, decision }, { ...contractor, decision: { ...separate, tax_year_1099: 2026 } },
        ] };
        else if (path.endsWith('/execute')) {
          active = records;
          json = { records };
        } else if (path.endsWith('/90/reverse')) {
          active = records.slice(1);
          json = { ...records[0], reversed_at: '2026-12-11T02:05:00Z', reversal_reason: reason };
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
    await page.getByRole('link', { name: 'Catch up past payments' }).click();
    await expect(page.getByText('No current catch-ups.')).toBeVisible();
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
    await page.getByLabel('Assumed paid date for #0081').fill(decision.assumed_date);
    await page.getByLabel(/Approve 2026/).check();
    await page.getByLabel('This is a separate check').check();
    await page.getByLabel('Reason for separate check').fill(separate.separate_reason);
    await expect(page.getByText(/2 of 2 selected · \$821.25/)).toBeVisible();
    await expect(page.getByText('In a current print package.')).toBeVisible();
    await capture('review');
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
    await expect(page.getByText('No earlier catch-ups.')).toBeVisible();
    await capture('results');
    await page.reload();
    await expect(button('Reverse catch-up')).toHaveCount(2);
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
    expect(writes).toEqual([
      ['POST', 'preview', '7', { cutoff }],
      ['POST', 'save_preview', '7', { preview_id: 20, selections: [{ id: 51, ...decision, pay_period_id: 12 }, { id: 52, ...separate }] }],
      ['POST', 'execute', '7', { preview_id: 21, confirmed_by: 'client', note }],
      ['POST', '90/reverse', '7', { reason }],
    ]);
  });
}
