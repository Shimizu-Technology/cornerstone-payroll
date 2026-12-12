import { expect, test } from '@playwright/test';

test('public product copy uses the current Federal Form 941 terminology', async ({ page }) => {
  await page.goto('/');

  await expect(
    page.getByRole('heading', { level: 1, name: /Payroll for Guam businesses, run by Cornerstone Accounting/i }),
  ).toBeVisible();
  await expect(page.getByText(/Federal Form 941/).first()).toBeVisible();
  await expect(page.getByText(/W-2GU/).first()).toBeVisible();
  await expect(page.getByText(/941-GU/)).toHaveCount(0);
});

test('phone home keeps the inquiry action in the first screen', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 700 });
  await page.goto('/');

  const inquiry = page.getByRole('link', { name: 'Ask about payroll for your business' });
  await expect(inquiry).toBeVisible();
  const actionBounds = await inquiry.boundingBox();
  const heroBounds = await page.locator('#overview').boundingBox();
  expect(actionBounds).not.toBeNull();
  expect(heroBounds).not.toBeNull();
  expect(actionBounds!.y + actionBounds!.height).toBeLessThan(700);
  expect(heroBounds!.height).toBeLessThan(1050);
});

test('public home says two-step sign-in is required for every account', async ({ page }) => {
  await page.goto('/');

  await expect(page.getByText('Two-step sign-in is required for every account.', { exact: false })).toBeVisible();
  await expect(page.getByText(/rolling out/i)).toHaveCount(0);
});
