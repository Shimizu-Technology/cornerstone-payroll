import { expect, test, type Page } from '@playwright/test';

// Print checks with no printer yet, in a real browser, against made-up records
// (fixtures/printer-setup-harness.tsx). With LOST_CHECK_SCREENSHOTS=<folder>,
// each step also saves a picture there.
const harnessModule = '/e2e/fixtures/printer-setup-harness.tsx';
const screenshotDir = process.env.LOST_CHECK_SCREENSHOTS;

async function picture(page: Page, name: string): Promise<void> {
  if (!screenshotDir) return;
  const width = page.viewportSize()?.width ?? 0;
  // Windows fade in and out; picture them once settled.
  await page.waitForTimeout(400);
  await page.screenshot({ path: `${screenshotDir}/${name}-${width}.png` });
}

for (const size of [{ width: 390, height: 844 }, { width: 1280, height: 800 }]) {
  test(`at ${size.width} wide, sets up a printer inside Print checks and keeps the checks picked`, async ({ page }) => {
    await page.setViewportSize(size);
    await page.goto('/');
    await page.addScriptTag({ type: 'module', content: `import { mountPrinterSetupHarness } from '${harnessModule}'; mountPrinterSetupHarness();` });

    const box = (number: string) => page.getByRole('checkbox', { name: `Select check ${number}` }).filter({ visible: true });
    await expect(box('8101')).toHaveCount(1);
    // Pick two of the three.
    for (const number of ['8101', '8102']) if (!(await box(number).isChecked())) await box(number).check();
    if (await box('8103').isChecked()) await box('8103').uncheck();

    const setUp = page.getByRole('button', { name: 'Set up a printer' }).filter({ visible: true });
    await setUp.scrollIntoViewIfNeeded();
    await picture(page, 'print-no-printer');
    await setUp.click();

    const manager = page.getByRole('dialog', { name: 'Set up a printer' });
    await expect(manager.getByLabel('Printer name')).toHaveValue('Office printer (bottom check)');
    await expect(manager.getByRole('link', { name: /Check printing setup page/ })).toBeVisible();
    await picture(page, 'printer-setup');

    await manager.getByRole('button', { name: 'Set up this printer' }).click();
    await expect(manager).toBeHidden();
    await expect(page.getByTestId('selected-printer')).toHaveText('Office printer (bottom check)');
    await expect(box('8101')).toBeChecked();
    await expect(box('8102')).toBeChecked();
    await expect(box('8103')).not.toBeChecked();
    await page.getByTestId('selected-printer').scrollIntoViewIfNeeded();
    await picture(page, 'printer-set-up');

    const calls = await page.evaluate(() => window.__printerSetupCalls);
    expect(calls).toEqual([
      expect.objectContaining({ method: 'POST', url: expect.stringContaining('/admin/printer_profiles'),
        body: { printer_profile: { name: 'Office printer (bottom check)', check_stock_type: 'bottom_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {} } } }),
      expect.objectContaining({ method: 'PUT', url: expect.stringContaining('/admin/printer_profile_selections/bottom_check'), body: { printer_profile_id: 61 } }),
    ]);
  });
  test(`at ${size.width} wide, finishes a pending setup and packages only the unchanged picked checks`, async ({ page }) => {
    await page.setViewportSize(size);
    await page.goto('/');
    await page.addScriptTag({ type: 'module', content: `import { mountPrinterSetupHarness } from '${harnessModule}'; mountPrinterSetupHarness(true);` });
    const box = (number: string) => page.getByRole('checkbox', { name: `Select check ${number}` }).filter({ visible: true });
    await expect(box('8102')).toBeChecked();
    await box('8103').uncheck();
    const setUp = page.getByRole('button', { name: 'Set up a printer' });
    await setUp.click();
    const manager = page.getByRole('dialog', { name: 'Set up a printer' });
    await manager.getByRole('button', { name: 'Set up this printer' }).click();
    await manager.getByRole('button', { name: 'Done' }).click();
    await setUp.click();
    await expect(manager.getByText('Setting up your printer…', { exact: true })).toBeVisible();
    await page.evaluate(() => window.__finishPrinterSetup?.());
    await expect(manager).toBeHidden();
    await expect(page.getByTestId('selected-printer')).toHaveText('Office printer (bottom check)');
    await expect(box('8101')).toBeChecked();
    await expect(box('8102')).not.toBeChecked();
    await expect(box('8103')).not.toBeChecked();
    const notice = page.getByText(/taken out of the selection.*different amount/);
    await notice.scrollIntoViewIfNeeded();
    await expect(notice).toBeVisible();
    await picture(page, 'printer-changed-selection');
    await page.getByRole('button', { name: 'Generate and save package' }).click();
    await expect.poll(() => page.evaluate(() => window.__printerSetupCalls?.filter(call => call.url.endsWith('/check_print_generations')).map(call => call.body)))
      .toEqual([expect.objectContaining({ payroll_item_ids: [41], non_employee_check_ids: [], printer_profile_id: 61 })]);
  });

}
