import { expect, type Locator, type Page } from '@playwright/test';

/** Opens one part of "How this client runs" by its title; with `edit`, its form too. Returns the open part. */
export async function openPart(page: Page, title: string, { edit = false } = {}): Promise<Locator> {
  const toggle = page.getByRole('button', { name: title, exact: true });
  await expect(toggle).toBeVisible();
  if (await toggle.getAttribute('aria-expanded') !== 'true') await toggle.click();
  await expect(toggle).toHaveAttribute('aria-expanded', 'true');
  const body = page.locator(`[id="${await toggle.getAttribute('aria-controls')}"]`);
  if (edit) await body.getByRole('button', { name: /^Edit / }).click();
  return body;
}
