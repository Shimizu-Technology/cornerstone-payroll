import { expect, test, type Page } from '@playwright/test';

// Lost check in a real browser, against made-up records (fixtures/lost-check-harness.tsx).
// With LOST_CHECK_SCREENSHOTS=<folder>, each step also saves a picture there.
const harnessModule = '/e2e/fixtures/lost-check-harness.tsx';
const screenshotDir = process.env.LOST_CHECK_SCREENSHOTS;
const LOST_REASON = 'Lost check — stop payment requested at bank';

async function mount(page: Page, scene: string, options: { linked?: boolean } = {}): Promise<void> {
  await page.goto('/');
  await page.addScriptTag({ type: 'module', content: `import { mountLostCheckHarness } from '${harnessModule}'; mountLostCheckHarness(${JSON.stringify(scene)}, ${JSON.stringify(options)});` });
}

// A window is pictured as the screen shows it, once it has faded in; a page whole.
async function picture(page: Page, name: string, { window = false } = {}): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 0;
  if (window) await page.waitForTimeout(400);
  await page.screenshot({ path: `${screenshotDir}/${name}-${width}.png`, fullPage: !window });
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 800 }]) {
  test.describe(`at ${size.width} wide`, () => {
    test.beforeEach(async ({ page }) => { await page.setViewportSize(size); });

    // The table shows from 640 wide, the cards below it.
    const visible = (page: Page, name: string | RegExp) => page.getByRole('button', { name }).filter({ visible: true });

    test('a printed check opens the reissue with the stop-payment reason, and keeps the amount', async ({ page }) => {
      await mount(page, 'paychecks');
      await expect(visible(page, 'Lost check #8101 for Avery Sample')).toHaveCount(1);
      await expect(visible(page, 'Lost check #8102 for Blake Example')).toHaveCount(1);
      await expect(visible(page, 'Reissue')).toHaveCount(1);
      await picture(page, 'paychecks');

      await visible(page, 'Lost check #8101 for Avery Sample').click();
      const dialog = page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' });
      await expect(dialog).toBeVisible();
      await expect(dialog.getByLabel(/Reason/)).toHaveValue(LOST_REASON);
      await expect(dialog.getByText('Payroll wages, taxes, deductions, and net pay stay exactly the same.')).toBeVisible();
      await expect(dialog.getByText(/can't be cashed|cannot be cashed/i)).toHaveCount(0);
      await picture(page, 'lost-check-printed', { window: true });

      await dialog.getByRole('button', { name: 'Make the new check' }).click();
      await expect(dialog).toBeHidden();
      const calls = await page.evaluate(() => window.__lostCheckCalls);
      expect(calls).toEqual([expect.objectContaining({ method: 'POST', url: expect.stringContaining('/payroll_items/41/reprint'), body: { reason: LOST_REASON } })]);
    });

    test('a check never printed says so and offers Print checks', async ({ page }) => {
      await mount(page, 'paychecks');
      await visible(page, 'Lost check #8103 for Casey Demo').click();
      const dialog = page.getByRole('dialog', { name: 'Check #8103 was never printed' });
      await expect(dialog.getByText(/no paper check to replace/)).toBeVisible();
      await picture(page, 'lost-check-never-printed', { window: true });
      await dialog.getByRole('button', { name: 'Print checks' }).click();
      await expect(page.getByRole('status').filter({ hasText: 'Print checks opened' })).toBeVisible();
      expect(await page.evaluate(() => window.__lostCheckCalls)).toEqual([]);
    });

    test('a link from the register or the employee page opens Lost check on that check', async ({ page }) => {
      await mount(page, 'paychecks', { linked: true });
      await expect(page.getByRole('dialog', { name: 'Lost, stolen or damaged check #8101' })).toBeVisible();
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
