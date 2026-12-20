import { expect, test, type Locator, type Page } from '@playwright/test';

// Shared admin buttons (timekeeping UX plan, W-A): a row of actions in an ActionGroup is one
// height, and size sm is 44px on phones and on any touch screen, and 36px with a mouse from 640px.
// The buttons are mounted from the real components with the app's real CSS; no API calls.

async function mount(page: Page): Promise<void> {
  await page.goto('/');
  // A string, so Playwright's transpiler leaves the browser-side import alone.
  await page.evaluate("import('/e2e/helpers/shared-buttons-harness.tsx').then((m) => m.mountAdminButtons())");
  await expect(page.getByRole('group', { name: 'Row actions' })).toBeVisible();
}

async function heights(group: Locator): Promise<number[]> {
  return group.locator(':scope > *').evaluateAll((els) => els.map((el) => el.getBoundingClientRect().height));
}

function expectEqual(values: number[], label: string): void {
  for (const value of values) expect(Math.abs(value - values[0]), `${label}: ${values.join(', ')}`).toBeLessThanOrEqual(0.5);
}

for (const width of [390, 1280]) {
  test.describe(`shared admin buttons on a touch screen at ${width}px`, () => {
    test.use({ viewport: { width, height: 844 }, hasTouch: true, isMobile: true });

    test('every button in a row is the same height and at least 44px', async ({ page }) => {
      await mount(page);
      expect(await page.evaluate(() => matchMedia('(pointer: coarse)').matches)).toBe(true);
      for (const name of ['Row actions', 'Equal actions']) {
        const group = page.getByRole('group', { name });
        const hs = await heights(group);
        expectEqual(hs, name);
        expect(Math.min(...hs), name).toBeGreaterThanOrEqual(44);
      }
    });

    test('equal-width groups give every button the same width', async ({ page }) => {
      await mount(page);
      const widths = await page.getByRole('group', { name: 'Equal actions' }).locator(':scope > *')
        .evaluateAll((els) => els.map((el) => el.getBoundingClientRect().width));
      expectEqual(widths, 'Equal actions widths');
    });
  });
}

test.describe('shared admin buttons with a mouse at 390px', () => {
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: false, isMobile: false });

  test('size sm is still 44px on a phone-width screen without touch', async ({ page }) => {
    await mount(page);
    expect(await page.evaluate(() => matchMedia('(pointer: fine)').matches)).toBe(true);
    const hs = await heights(page.getByRole('group', { name: 'Row actions' }));
    expectEqual(hs, 'Row actions');
    expect(hs[0]).toBeGreaterThanOrEqual(44);
  });
});

test.describe('shared admin buttons with a mouse at 1280px', () => {
  test.use({ viewport: { width: 1280, height: 800 }, hasTouch: false, isMobile: false });

  test('size sm is 36px (not the old 30px) and a row stays one height', async ({ page }) => {
    await mount(page);
    expect(await page.evaluate(() => matchMedia('(pointer: fine)').matches)).toBe(true);
    const hs = await heights(page.getByRole('group', { name: 'Row actions' }));
    expectEqual(hs, 'Row actions');
    expect(hs[0]).toBeGreaterThanOrEqual(36);
    expect(hs[0]).toBeLessThan(44);
  });
});
