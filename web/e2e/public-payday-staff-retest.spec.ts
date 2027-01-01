import { expect, test, type Locator, type Page } from '@playwright/test';

const before = process.env.P26A_BEFORE === '1';
const evidenceDir = process.env.P26A_EVIDENCE;
const item = {
  id: 3, pay_period_id: 2, employee_id: 7, employee_name: 'Piper Example', company_id: 1,
  employment_type: 'hourly', pay_rate: 15, hours_worked: 40, overtime_hours: 0,
  holiday_hours: 0, pto_hours: 0, bonus: 0, reported_tips: 50, tips_paid_out: 0,
  gross_pay: 650, net_pay: 570, total_deductions: 80, withholding_tax: 20, social_security_tax: 40.30, medicare_tax: 9.43,
  check_number: '8101', check_status: 'prepared', reconciliation_status: 'prepared',
  payment_delivery_method: 'paper_check', statement_only: false, effective_payment_delivery_method: 'paper_check', events: [],
};
const run = {
  id: 2, company_id: 1, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2026-12-31',
  status: 'committed', cycle: 'regular', run_purpose: 'regular',
  can_issue_corrective_paycheck: true, payroll_items: [item],
};
const authority = 'United States Treasury';
const obligation = {
  key: '2:treasury', pay_period_id: 2, authority, status: 'unpaid', liability_date: run.pay_date,
  period_start: run.start_date, period_end: run.end_date, pay_date: run.pay_date,
  calculated_amount: 120, paid_amount: 0, prepared_amount: 0, outstanding_amount: 120, unreserved_amount: 120,
  due_date: null, entry_ids: [], payments: [], categories: [{ category: 'employee_social_security', amount: 120 }],
};

async function fixtures(page: Page, status = 'committed') {
  const savedReceipts: unknown[] = [];
  await page.route('**/api/v1/**', async route => {
    const path = new URL(route.request().url()).pathname.split('/api/v1')[1];
    const bodies: Record<string, unknown> = {
      '/auth/me': { user: { id: 1, name: 'Demo Reviewer', email: 'review@example.test', role: 'admin', company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations'] } },
      '/companies': { companies: [{ id: 1, name: 'Demo Data Kitchen', active: true, payroll_environment: 'live' }], current_company_id: 1, can_switch_company: false },
      '/admin/companies/1': { company: { id: 1, name: 'Demo Data Kitchen', next_check_number: 8102 } },
      '/admin/pay_periods/2': { pay_period: { ...run, status, payroll_items: status === 'draft' ? [] : [item] } },
      '/admin/pay_periods/2/checks': { checks: [item], direct_deposit_items: [], earnings_statement_items: [item], meta: { total: 1, prepared: 1 } },
      '/admin/tax_year_readiness': { verified_years: [2026], warnings: [] },
      '/admin/pay_periods/2/source_freshness': { source_freshness: { applies: false, release_allowed: true } },
      '/admin/payroll_history': { data: [], meta: { total_pages: 1, statuses: {}, sources: {}, years: [] } },
      '/admin/non_employee_checks': { non_employee_checks: [] },
      '/admin/pay_periods/2/non_employee_checks': { non_employee_checks: [] },
      '/admin/pay_periods/2/supplemental_pay_periods': { supplemental_pay_periods: [] },
      '/admin/pay_periods/2/timecards': [],
      '/admin/pay_periods/2/payroll_field_inputs': { payroll_field_inputs: { fields: [], assignments: [] } },
      '/admin/employees/7': { data: { id: 7, company_id: 1, first_name: 'Piper', last_name: 'Example', employment_type: 'hourly', status: 'active', pay_rate: 15 } },
      '/admin/reports/employee_pay_history': { report: { history: [], summary: {} } },
      '/admin/employees/7/notes': { data: [{ id: 1, body: 'Demo note for the next payroll.', created_at: '2026-12-29T03:00:00Z', author_name: 'Demo Reviewer', hidden: false }], meta: { total_count: 1, returned_count: 1, truncated: false } },
      '/admin/payroll_liability_center': { payroll_liability_center: {
        company_id: 1, as_of: run.pay_date, remittance_recording_enabled: true, remittance_estimates_enabled: false,
        totals: { calculated_amount: 120, outstanding_amount: 120, unreserved_amount: 120, prepared_amount: 0, paid_amount: 0, overdue_count: 0 },
        obligations: [obligation], payments: [],
      } },
      '/admin/remittance_recording': { withdraw_only: false, periods: [{ id: 2, start_date: run.start_date, end_date: run.end_date }],
        next_page: null, reservations: [], settlements: [] },
    };
    if (path === '/admin/pay_periods/2/corrective_paycheck_preview') {
      const tips = route.request().postDataJSON().corrected_inputs.reported_tips ?? item.reported_tips;
      const extra = tips - item.reported_tips;
      return route.fulfill({ json: {
        original: item, recorded: item,
        corrected: { ...item, reported_tips: tips, gross_pay: item.gross_pay + extra, net_pay: item.net_pay + extra },
        deltas: { reported_tips: extra, gross_pay: extra, net_pay: extra, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0 },
        meta: { is_zero_change: extra === 0, will_generate_check: extra > 0, active_corrective_count: 0, review_digest: 'a'.repeat(64) },
      } });
    }
    if (path === '/admin/remittance_recording' && route.request().method() === 'POST') {
      savedReceipts.push(route.request().postDataJSON());
      return route.fulfill({ json: { settlement: { unapplied_amount: '0' }, review_message: null } });
    }
    if (path.endsWith('/comparison') || path.endsWith('/cable_ticket')) return route.fulfill({ status: 404, json: { error: 'Unavailable in this fixture' } });
    return route.fulfill({ json: bodies[path] ?? { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
  });
  return savedReceipts;
}

async function capture(page: Page, target: Locator, name: string) {
  await expect(target).toBeVisible();
  await target.evaluate(element => element.scrollIntoView({ block: 'center', inline: 'nearest' }));
  const metrics = await target.evaluate(element => ({
    overflow: document.documentElement.scrollWidth - innerWidth,
    y: Math.round(element.getBoundingClientRect().top),
    height: innerHeight,
    navToggles: [...document.querySelectorAll('[aria-label="Open navigation"], [aria-label="Toggle sidebar"], [aria-label="Open menu"]')]
      .filter(node => node.getBoundingClientRect().width > 0).length,
  }));
  expect(metrics.overflow).toBeLessThanOrEqual(1);
  if (!evidenceDir) return;
  console.log(`${name} at ${page.viewportSize()?.width}: ${JSON.stringify(metrics)}`);
  await page.evaluate(() => {
    if (document.getElementById('staff-retest-demo-label')) return;
    const label = document.createElement('div');
    label.id = 'staff-retest-demo-label';
    label.textContent = 'DEMO DATA';
    label.style.cssText = 'position:fixed;top:3px;left:50%;transform:translateX(-50%);z-index:99999;pointer-events:none;padding:2px 8px;border-radius:4px;background:#1f2937;color:#fff;font:600 10px system-ui';
    document.body.append(label);
  });
  await page.screenshot({ path: `${evidenceDir}/${before ? 'before' : 'after'}-${page.viewportSize()?.width}-${name}.png`, animations: 'disabled' });
}

test('a busy tax evidence save asks before the client picker, search, and Back', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  await fixtures(page);
  await page.route(/\/api\/v1\/companies(?:\?|$)/, route => route.fulfill({ json: {
    companies: [
      { id: 1, organization_id: 1, name: 'Demo Data Kitchen', active: true, payroll_environment: 'live' },
      { id: 2, organization_id: 1, name: 'Demo Data Market', active: true, payroll_environment: 'live' },
    ],
    current_company_id: 1, can_switch_company: true,
  } }));

  let finishSave!: () => void;
  const hold = new Promise<void>(resolve => { finishSave = resolve; });
  await page.route('**/api/v1/admin/remittance_recording', async route => {
    if (route.request().method() !== 'POST') return route.fallback();
    await hold;
    return route.fulfill({ status: 422, json: { error: 'Receipt was refused.' } });
  });

  await page.goto('/checks-payments?tab=payments');
  await page.getByRole('tab', { name: 'Taxes owed' }).click();
  await page.getByRole('button', { name: 'Already paid this?' }).click();
  const payment = page.getByRole('dialog', { name: 'Record payment' });
  await payment.getByLabel('Confirmation number').fill('DEMO-EFTPS');
  await payment.getByLabel('Total payment').fill('120');
  await payment.getByRole('button', { name: 'Save payment evidence' }).click();
  await expect(payment.getByRole('button', { name: 'Saving…' })).toBeDisabled();

  const stayOnTaxesOwed = async (attempt: () => Promise<unknown>) => {
    const prompt = page.waitForEvent('dialog').then(async dialog => {
      const message = dialog.message();
      await dialog.dismiss();
      return message;
    });
    await attempt();
    expect(await prompt).toBe('This is still being saved. If you leave now, check Payment and wage evidence in Taxes owed to see whether it was saved.');
    await expect(page).toHaveURL(/tab=taxes-owed/);
    await expect(payment.getByRole('button', { name: 'Saving…' })).toBeDisabled();
  };

  try {
    // Exercise the picker and command handlers even with their controls inert behind the active dialog.
    const menu = page.getByRole('navigation', { name: 'Main menu', includeHidden: true });
    await menu.getByRole('button', { name: /Demo Data Kitchen/, includeHidden: true }).dispatchEvent('click');
    await stayOnTaxesOwed(() => menu.getByRole('button', { name: 'Demo Data Market', exact: true, includeHidden: true }).dispatchEvent('click'));
    await page.keyboard.press('Control+Alt+k');
    const search = page.getByRole('dialog', { name: 'Switch client', includeHidden: true });
    await stayOnTaxesOwed(() => search.getByRole('button', { name: /Demo Data Market/, includeHidden: true }).dispatchEvent('click'));
    await stayOnTaxesOwed(() => page.evaluate(() => history.back()));
    await expect(menu.getByRole('button', { name: /Demo Data Kitchen/, includeHidden: true })).toBeVisible();
  } finally {
    finishSave();
  }
  // The window stays open with the reason and everything typed.
  await expect(payment.getByRole('alert')).toHaveText('Receipt was refused.');
  await expect(payment.getByLabel('Confirmation number')).toHaveValue('DEMO-EFTPS');
  await expect(payment.getByLabel('Total payment')).toHaveValue('120');
});

for (const width of [390, 1280]) {
  test.describe(`staff retest at ${width}px`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize({ width, height: width === 390 ? 844 : 900 }); });

    test('Lost check in the first list opens by keyboard and returns focus', async ({ page }) => {
      await fixtures(page);
      await page.goto('/companies/1/pay-runs/2/checks');
      const row = page.getByRole('listitem', { name: 'Pay stub for Piper Example' });
      await capture(page, row.getByRole('button', { name: 'View stub' }), 'lost-check');
      if (before) return;
      await expect(page.getByText('Saved for printing', { exact: true }).filter({ visible: true })).toBeVisible();
      const action = row.getByRole('button', { name: 'More for Piper Example' });
      await action.press('Enter');
      await page.getByRole('menuitem', { name: /Lost check.*torn or damaged/ }).press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await expect(dialog).toBeVisible();
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();
      await expect(action).toBeFocused();
    });

    test('comparison looks actionable and opens with Space', async ({ page }) => {
      await fixtures(page, 'calculated');
      await page.goto('/companies/1/pay-runs/2/work');
      const compare = page.locator('summary', { hasText: 'Compare with last payday' });
      await capture(page, compare, 'compare');
      if (before) return;
      expect(await compare.evaluate(el => getComputedStyle(el).borderTopWidth)).toBe('1px');
      await compare.press('Space');
      await expect(page.getByRole('heading', { name: 'Previous Pay Period Comparison' })).toBeVisible();
      await expect(compare).toBeFocused();
    });

    test('printer setup is the next action when there is no printer', async ({ page }) => {
      await page.goto('/');
      await page.addScriptTag({ type: 'module', content: "import { mountPrinterSetupHarness } from '/e2e/fixtures/printer-setup-harness.tsx'; mountPrinterSetupHarness();" });
      const setup = page.getByRole('button', { name: 'Set up a printer', exact: true });
      if (width === 390 && evidenceDir && !before) {
        await page.getByRole('textbox', { name: 'Check number for Avery Sample' }).filter({ visible: true })
          .evaluate(el => el.scrollIntoView({ block: 'center' }));
      }
      await capture(page, setup, 'print-setup');
      if (before) return;
      const help = page.getByText(/Set up your printer once so the check lines up/);
      await expect(help).toBeVisible();
      await expect(help).toContainText('Checks you picked stay picked if their details are still the same.');
      const footer = setup.locator('..');
      const close = footer.getByRole('button', { name: 'Close', exact: true });
      const [helpBox, closeBox, setupBox] = await Promise.all([help.boundingBox(), close.boundingBox(), setup.boundingBox()]);
      if (width === 390) {
        expect(helpBox!.y + helpBox!.height).toBeLessThan(setupBox!.y);
        expect(setupBox!.y + setupBox!.height).toBeLessThan(closeBox!.y);
      } else {
        const leftInset = await help.evaluate(el => {
          const footer = el.parentElement!;
          return el.getBoundingClientRect().left - footer.getBoundingClientRect().left - parseFloat(getComputedStyle(footer).paddingLeft);
        });
        expect(Math.abs(leftInset)).toBeLessThan(1);
        expect(helpBox!.x + helpBox!.width).toBeLessThan(closeBox!.x);
        expect(closeBox!.x + closeBox!.width).toBeLessThan(setupBox!.x);
      }
      await expect(page.getByRole('option', { name: 'Not saved yet', exact: true })).toHaveCount(1);
      await expect(page.getByRole('option', { name: 'Saved or printed', exact: true })).toHaveCount(1);
      await expect(page.getByRole('button', { name: 'Get checks ready' })).toHaveCount(0);
      await setup.press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Set up a printer' });
      await expect(dialog).toBeVisible();
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();
      await expect(setup).toBeFocused();
    });

    test('a covered Results trigger closes its menu and takes focus back', async ({ page }) => {
      await fixtures(page);
      await page.goto('/companies/1/pay-runs/2/work');
      const results = page.locator('#payroll-results > summary');
      await expect(results).toBeVisible();
      if (!(await results.evaluate(el => (el.parentElement as HTMLDetailsElement).open))) await results.press('Enter');
      const actions = page.getByLabel('More actions for Piper Example').filter({ visible: true }).first();
      await actions.evaluate(el => el.scrollIntoView({ block: 'center' }));
      await actions.press('Enter');
      const correct = actions.locator('..').getByRole('button', { name: 'Replace check', exact: true });
      await correct.focus();

      const reads = await actions.evaluate(async (trigger) => {
        await new Promise<void>(resolve => requestAnimationFrame(() => resolve()));
        const { left, top, width, height } = trigger.getBoundingClientRect();
        const cover = document.createElement('div');
        Object.assign(cover.style, { position: 'fixed', zIndex: '9000', left: `${left}px`, top: `${top}px`,
          width: `${width}px`, height: `${height}px` });
        document.body.append(cover);
        const hitTest = document.elementFromPoint.bind(document);
        let count = 0;
        document.elementFromPoint = (x, y) => {
          if (x === left + width / 2 && y === top + height / 2) count += 1;
          return hitTest(x, y);
        };
        window.dispatchEvent(new Event('resize'));
        window.visualViewport?.dispatchEvent(new Event('resize'));
        window.visualViewport?.dispatchEvent(new Event('scroll'));
        await new Promise<void>(resolve => requestAnimationFrame(() => resolve()));
        document.elementFromPoint = hitTest;
        cover.remove();
        return count;
      });
      expect(reads).toBe(1);
      await expect(correct).toBeHidden();
      await expect(actions).toBeFocused();
    });

    test('the Bonus selection explains the next step without moving focus', async ({ page }) => {
      await fixtures(page);
      await page.goto('/companies/1/pay-runs');
      await page.getByRole('button', { name: 'New Pay Period' }).press('Enter');
      const dialog = page.getByRole('dialog', { name: 'New Pay Period' });
      const purpose = dialog.getByLabel('Run purpose');
      await purpose.focus();
      await purpose.selectOption('bonus');
      await capture(page, purpose, 'bonus');
      if (!before) {
        await expect(dialog.getByText(/choose who gets a bonus and enter each amount/)).toBeVisible();
        await expect(purpose).toBeFocused();
      }
    });

    test('corrective paycheck shows the accepted date and live differences', async ({ page }) => {
      await fixtures(page);
      await page.clock.setFixedTime(new Date('2026-12-29T02:00:00Z'));
      await page.goto('/companies/1/pay-runs/2/work');
      const results = page.locator('#payroll-results > summary');
      await expect(results).toBeVisible();
      if (!(await results.evaluate(el => (el.parentElement as HTMLDetailsElement).open))) await results.press('Enter');
      const actions = page.getByLabel('More actions for Piper Example').filter({ visible: true }).first();
      await actions.scrollIntoViewIfNeeded();
      await actions.press('Enter');
      const correct = actions.locator('..').getByRole('button', { name: 'Correct', exact: true });
      if (width === 390 && !before) {
        // On phones, a page scroll can arrive after keyboard focus enters the menu.
        await expect(correct).toBeVisible();
        await correct.focus();
        await page.evaluate(() => new Promise<void>(resolve => {
          document.addEventListener('scroll', () => resolve(), { once: true });
          window.scrollBy(0, window.scrollY >= 20 ? -20 : 20);
        }));
        await expect(correct).toBeFocused();
      }
      await correct.press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Issue Corrective Paycheck' });
      const tips = dialog.getByLabel('Reported tips', { exact: true });
      await expect(tips).toBeEnabled();
      await tips.fill('65');
      if (!before) await expect(dialog.getByRole('heading', { name: 'Extra pay on a separate check' })).toBeVisible();
      await capture(page, tips, 'corrective-paycheck');
      if (!before) {
        await expect(tips.locator('../..').getByText('Difference +$15.00', { exact: true })).toBeVisible();
        await expect(dialog.getByLabel(/Corrective check pay date/)).toHaveValue('2026-12-31');
        await expect(tips).toBeFocused();
      }
    });

    test('a draft hides the empty payroll menu', async ({ page }) => {
      await fixtures(page, 'draft');
      await page.goto('/companies/1/pay-runs/2/work');
      const header = page.getByRole('region', { name: 'Payroll processing actions' });
      const menu = header.getByLabel('More payroll actions');
      if (before) await menu.press('Enter');
      await capture(page, header, 'empty-menu');
      if (!before) await expect(menu).toHaveCount(0);
    });

    test('already-paid EFTPS opens receipt recording and gives an accurate confirmation', async ({ page }) => {
      const savedReceipts = await fixtures(page);
      await page.goto('/checks-payments?tab=taxes-owed&company=1');
      const prepare = page.getByRole('button', { name: 'Prepare $120.00', exact: true });
      if (!before) await expect(page.getByRole('button', { name: 'Already paid this?' })).toBeVisible();
      await capture(page, prepare, 'tax-receipt');
      if (before) return;
      const history = page.getByRole('region', { name: 'Paid history' });
      const [from, through] = await Promise.all([
        history.getByLabel('Paid history from').boundingBox(),
        history.getByLabel('Paid history through').boundingBox(),
      ]);
      const historyBox = (await history.boundingBox())!;
      for (const date of [from!, through!]) {
        expect(date.x).toBeGreaterThanOrEqual(historyBox.x);
        expect(date.x + date.width).toBeLessThanOrEqual(historyBox.x + historyBox.width);
      }
      if (evidenceDir) await capture(page, history, 'paid-history');
      const action = page.getByRole('button', { name: 'Already paid this?' });
      await action.press('Enter');
      const dialog = page.getByRole('dialog', { name: 'Record payment' });
      await expect(dialog.getByLabel('Payment date', { exact: true })).toBeVisible();
      await dialog.getByLabel('Method').selectOption('eftps');
      await dialog.getByLabel('Confirmation number').fill('DEMO-EFTPS');
      await dialog.getByLabel('Total payment').fill('120');
      await dialog.getByRole('button', { name: 'Save payment evidence' }).press('Enter');
      await expect(page.getByRole('status').filter({ hasText: 'EFTPS payment recorded.' })).toBeFocused();
      expect(savedReceipts).toEqual([expect.objectContaining({ settlement: expect.objectContaining({ method: 'eftps', reference: 'DEMO-EFTPS' }) })]);
    });

    test('Commit explains itself before opening the confirmation', async ({ page }) => {
      await fixtures(page, 'approved');
      await page.goto('/companies/1/pay-runs/2/work');
      const commit = page.getByRole('region', { name: 'Payroll processing actions' }).getByRole('button', { name: 'Commit', exact: true });
      await capture(page, commit, 'commit');
      if (before) return;
      await expect(commit).toHaveAccessibleDescription(/Commit locks this payroll in/);
      await commit.press('Enter');
      const dialog = page.getByRole('dialog', { name: /Commit and finalize payroll/ });
      await expect(dialog).toBeVisible();
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();
      await expect(commit).toBeFocused();
    });

    test('Staff notes count and jump work from the employee header by keyboard', async ({ page }) => {
      await fixtures(page);
      await page.goto('/companies/1/employees/7/overview');
      const name = page.getByRole('heading', { name: 'Piper Example' }).first();
      const link = page.getByRole('link', { name: 'Staff notes (1)' });
      if (!before) await expect(link).toBeVisible();
      await capture(page, name, 'staff-notes');
      if (before) return;
      await link.press('Enter');
      await expect(page.getByRole('region', { name: 'Notes' })).toBeFocused();
      await expect(page.getByText('Demo note for the next payroll.')).toBeInViewport();
    });
  });
}
