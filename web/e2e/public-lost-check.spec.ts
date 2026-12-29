import { expect, test, type Page } from '@playwright/test';

// Lost check in a real browser, against made-up records (fixtures/lost-check-harness.tsx).
// With LOST_CHECK_SCREENSHOTS=<folder>, each step also saves a picture there.
const harnessModule = '/e2e/fixtures/lost-check-harness.tsx';
const screenshotDir = process.env.LOST_CHECK_SCREENSHOTS;

async function mount(page: Page, scene: string, options: { linked?: boolean; slowReload?: boolean } = {}): Promise<void> {
  await page.goto('/');
  await page.addScriptTag({ type: 'module', content: `import { mountLostCheckHarness } from '${harnessModule}'; mountLostCheckHarness(${JSON.stringify(scene)}, ${JSON.stringify(options)});` });
}

// A window is pictured as the screen shows it, once it has faded in; a page whole.
async function picture(page: Page, name: string, { window = false } = {}): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 0;
  if (window) await page.waitForTimeout(400);
  expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(1);
  await page.screenshot({ path: `${screenshotDir}/${name}-${width}.png`, fullPage: !window, animations: 'disabled' });
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 800 }]) {
  test.describe(`at ${size.width} wide`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(size); });

    // The table shows from 640 wide, the cards below it.
    const visible = (page: Page, name: string | RegExp) => page.getByRole('button', { name }).filter({ visible: true });

    test('a printed check requires a stop-payment answer before reissue and keeps the amount', async ({ page }) => {
      await mount(page, 'paychecks');
      await expect(visible(page, 'Lost check #8101 for Avery Sample')).toHaveCount(1);
      await expect(visible(page, 'Lost check #8102 for Blake Example')).toHaveCount(1);
      await expect(visible(page, 'Reissue')).toHaveCount(1);
      await picture(page, 'paychecks');

      await visible(page, 'Lost check #8101 for Avery Sample').click();
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await expect(dialog).toBeVisible();
      const yes = dialog.getByRole('radio', { name: 'Yes' });
      await expect(yes).not.toBeChecked();
      await expect(dialog.getByRole('button', { name: 'Make the new check' })).toBeDisabled();
      await expect(dialog.getByText('Payroll wages, taxes, deductions, and net pay stay exactly the same.')).toBeVisible();
      await expect(dialog.getByText(/can't be cashed|cannot be cashed/i)).toHaveCount(0);
      await picture(page, 'lost-check-printed', { window: true });

      await yes.check();
      await dialog.getByRole('button', { name: 'Make the new check' }).click();
      await expect(dialog).toBeHidden();
      const calls = await page.evaluate(() => window.__lostCheckCalls);
      expect(calls).toEqual([expect.objectContaining({ method: 'POST', url: expect.stringContaining('/payroll_items/41/reprint'), body: { expected_check_number: '8101', purpose: 'lost_check', bank_stop_payment: 'requested' } })]);
    });

    test('no print record asks about printing outside Payroll and offers Print checks', async ({ page }) => {
      await mount(page, 'paychecks');
      await visible(page, 'Lost check #8103 for Casey Demo').click();
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8103' });
      await expect(dialog.getByText(/Was it printed outside Payroll/)).toBeVisible();
      await picture(page, 'lost-check-no-print-record', { window: true });
      await dialog.getByRole('button', { name: 'Print checks' }).click();
      await expect(page.getByRole('status').filter({ hasText: 'Print checks opened' })).toBeVisible();
      expect(await page.evaluate(() => window.__lostCheckCalls)).toEqual([]);
    });

    test('keeps the lost-check flow for a check in an outdated package', async ({ page }) => {
      await mount(page, 'paychecks');
      await visible(page, 'Lost check #8102 for Blake Example').click();
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8102' });
      await expect(dialog.getByText(/may already be on paper/)).toBeVisible();
      await expect(dialog.getByText(/no record of this check being printed/)).toHaveCount(0);
      await picture(page, 'lost-check-outdated-package', { window: true });
    });

    test('shows the new Payments & check register name in the liability ledger', async ({ page }) => {
      await mount(page, 'liability-ledger');
      await expect(page.getByText(/track settlement in Payments & check register/)).toBeVisible();
      await picture(page, 'liability-ledger');
    });

    test('shows the clearing evidence and leaves out Void on a pay-run payment', async ({ page }) => {
      await mount(page, 'other-payments');
      await expect(page.getByText('Cleared', { exact: true })).toBeVisible();
      await expect(page.getByRole('button', { name: 'Void', exact: true })).toHaveCount(0);
      await picture(page, 'pay-run-other-payments');
    });

    test('shows the Payments & check register name in Live activity', async ({ page }) => {
      await mount(page, 'activity');
      const area = page.getByText('Payments & check register', { exact: true }).filter({ visible: true });
      await area.scrollIntoViewIfNeeded();
      await expect(area).toBeVisible();
      await picture(page, 'live-activity-payments', { window: true });
    });

    test('opens the existing void and reissue windows on the reviewed number', async ({ page }) => {
      await mount(page, 'paychecks');
      await visible(page, /^Void$/).first().click();
      const voidCheck = page.getByRole('dialog', { name: 'Void Check' });
      await expect(voidCheck.getByText('Void Check #8101')).toBeVisible();
      await picture(page, 'void-paycheck', { window: true });
      await voidCheck.getByRole('button', { name: 'Cancel' }).click();
      await visible(page, 'Reissue').click();
      await expect(page.getByRole('dialog', { name: 'Reissue Check #8104' })).toBeVisible();
      await picture(page, 'reissue-paycheck', { window: true });
    });

    test('a link from the register or the employee page opens Lost check on that check', async ({ page }) => {
      await mount(page, 'paychecks', { linked: true });
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await expect(dialog).toBeVisible();
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();
      await picture(page, 'linked-lost-check-closed', { window: true });
      await expect(page.locator('[data-check-row="41"]').filter({ visible: true })).toBeFocused();
    });

    test('after a linked lost check gets a new number, focus is on that check in the reloaded list', async ({ page }) => {
      await mount(page, 'paychecks', { linked: true });
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await dialog.getByRole('radio', { name: 'Yes' }).check();
      await dialog.getByRole('button', { name: 'Make the new check' }).click();
      await expect(dialog).toBeHidden();
      await expect(page.locator('[data-check-row="41"]').filter({ visible: true })).toBeFocused();
    });

    test('after a lost check opened from its own row gets a new number, focus is on that check', async ({ page }) => {
      await mount(page, 'paychecks');
      await page.getByRole('button', { name: /^Lost check #8101/ }).filter({ visible: true }).click();
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await dialog.getByRole('radio', { name: 'Yes' }).check();
      await dialog.getByRole('button', { name: 'Make the new check' }).click();
      await expect(dialog).toBeHidden();
      await expect(page.locator('[data-check-row="41"]').filter({ visible: true })).toBeFocused();
    });

    test('with a slow list reload, focus goes to the check only once the list has loaded, on its new number', async ({ page }) => {
      await mount(page, 'paychecks', { slowReload: true });
      await page.getByRole('button', { name: /^Lost check #8101/ }).filter({ visible: true }).click();
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await dialog.getByRole('radio', { name: 'Yes' }).check();
      // Every element that takes focus from here on, so a moment in an old row is caught too.
      await page.evaluate(() => {
        const seen: Array<string | null> = [];
        (window as unknown as { __focusedRows: Array<string | null> }).__focusedRows = seen;
        document.addEventListener('focusin', (event) => {
          seen.push((event.target as Element | null)?.closest('[data-check-row]')?.getAttribute('data-check-row') ?? null);
        }, true);
      });
      await dialog.getByRole('button', { name: 'Make the new check' }).click();
      await expect(dialog).toBeHidden();

      // The reload is still out: nothing in the old list has taken focus, even for a moment.
      await page.waitForTimeout(300);
      expect(await page.evaluate(() => document.activeElement?.closest('[data-check-row]')?.getAttribute('data-check-row') ?? null)).toBeNull();
      expect(await page.evaluate(() => (window as unknown as { __focusedRows: Array<string | null> }).__focusedRows.filter(Boolean))).toEqual([]);

      await page.evaluate(() => window.__releaseChecksReload?.());
      const row = page.locator('[data-check-row="41"]').filter({ visible: true });
      await expect(row).toBeFocused();
      await expect(row.locator('input').first()).toHaveValue('8150');
    });

    test('a read-only payment link highlights and scrolls to the named check', async ({ page }) => {
      const company = { id: 7, name: 'Harbor Finch Demo', organization_id: 4, organization_name: 'Tasa Bookkeeping',
        active: true, payroll_environment: 'live', workspace_can_write: false, demo: true };
      const items = Array.from({ length: 24 }, (_, index) => ({
        id: index + 1, employee_id: index + 1, employee_name: `Demo Worker ${index + 1}`, payroll_included: true,
        check_number: String(8100 + index), check_status: 'delivered', effective_payment_delivery_method: 'paper_check',
        gross_pay: 1200, net_pay: 960,
      }));
      await page.route('**/api/v1/**', route => {
        const path = new URL(route.request().url()).pathname;
        if (path.endsWith('/auth/me')) return route.fulfill({ json: { user: {
          id: 1, role: 'accountant', name: 'Demo Accountant', organization_id: 4, company_id: 7, assigned_company_ids: [7],
        } } });
        if (path.endsWith('/companies')) return route.fulfill({ json: { companies: [company], current_company_id: 7 } });
        if (path.endsWith('/admin/pay_periods/8')) return route.fulfill({ json: { pay_period: {
          id: 8, company_id: 7, status: 'committed', run_purpose: 'regular', start_date: '2026-12-14',
          end_date: '2026-12-27', pay_date: '2026-12-31', payroll_items: items,
        } } });
        return route.fulfill({ status: 404, json: { error: 'Unused fixture endpoint' } });
      });

      await page.goto('/companies/7/pay-runs/8/checks?check=24&lost=1');
      const employee = page.getByRole('link', { name: 'Demo Worker 24', exact: true }).filter({ visible: true });
      await expect(employee).toBeVisible();
      await picture(page, 'read-only-linked-payment', { window: true });
      await expect(employee).toBeInViewport();
      const target = page.locator('[data-linked-payment]').filter({ visible: true });
      await expect(target).toContainText('Demo Worker 24');
      await expect(target).toHaveClass(/ring-primary-300/);
      await expect(target).not.toHaveCSS('background-color', 'rgb(255, 255, 255)');
      await expect(page.getByRole('dialog')).toHaveCount(0);
    });

    test('a tap on a register row opens that check; Lost check opens it with the window', async ({ page }) => {
      await mount(page, 'register');
      await expect(page.getByText('Avery Sample')).toBeVisible();
      await picture(page, 'register');
      await page.getByTestId('register-row-payroll_item-41').getByText(/Register date/).click();
      await expect(page.getByTestId('harness-location')).toHaveText('/companies/7/pay-runs/8/checks?check=41');

      await page.getByRole('button', { name: 'Lost check #8102 for Blake Example' }).click();
      await expect(page.getByTestId('harness-location')).toHaveText('/companies/7/pay-runs/8/checks?check=42&lost=1');
      await expect(page.getByRole('button', { name: /Lost check #8104/ })).toHaveCount(0);
      await expect(page.getByRole('button', { name: /Lost check #5101/ })).toHaveCount(0);
    });

    test('empty pages point to each other', async ({ page }) => {
      await mount(page, 'paychecks-empty');
      await expect(page.getByRole('link', { name: 'Payments & check register' })).toBeVisible();
      await picture(page, 'paychecks-empty');
      await mount(page, 'register-empty');
      await expect(page.getByRole('link', { name: 'open pay periods' })).toBeVisible();
      await picture(page, 'register-empty');
    });

    test('Replace check says when it is the wrong tool and links to Lost check', async ({ page }) => {
      await mount(page, 'replace');
      const dialog = page.getByRole('dialog', { name: 'Replace check (uncashed)' });
      await expect(dialog.getByRole('note')).toContainText('This is the wrong tool');
      await expect(dialog.getByRole('link', { name: 'Lost check' })).toHaveAttribute('href', '/companies/7/pay-runs/8/checks?check=41&lost=1');
      await picture(page, 'replace-check', { window: true });
    });
  });
}
