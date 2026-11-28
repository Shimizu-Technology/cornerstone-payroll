import { expect, test } from '@playwright/test';

test('public product copy uses the current Federal Form 941 terminology', async ({ page }) => {
  await page.goto('/');

  await expect(
    page.getByRole('heading', { level: 1, name: /Send hours, review payroll, and keep every pay period in one place/i }),
  ).toBeVisible();
  await expect(page.getByText(/Federal Form 941/).first()).toBeVisible();
  await expect(page.getByText(/W-2GU/).first()).toBeVisible();
  await expect(page.getByText(/941-GU/)).toHaveCount(0);
});

test('phone home keeps a product navigation action in the first screen', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 700 });
  await page.goto('/');

  const explore = page.getByRole('link', { name: 'See how it works' });
  await expect(explore).toBeVisible();
  const actionBounds = await explore.boundingBox();
  const heroBounds = await page.locator('#workflow').boundingBox();
  expect(actionBounds).not.toBeNull();
  expect(heroBounds).not.toBeNull();
  expect(actionBounds!.y + actionBounds!.height).toBeLessThan(700);
  expect(heroBounds!.height).toBeLessThan(1050);
});
