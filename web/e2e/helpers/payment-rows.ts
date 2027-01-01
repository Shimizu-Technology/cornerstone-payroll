import type { Locator, Page } from '@playwright/test';

/**
 * A payment's action on Payments & check register: its main button, or the
 * item under More, which this opens. Pass the payment's row when several are listed.
 */
export async function paymentAction(scope: Page | Locator, name: string | RegExp): Promise<Locator> {
  const more = scope.getByRole('button', { name: /^More actions for the payment to/ }).first();
  await more.waitFor();
  const main = scope.getByRole('button', { name, exact: typeof name === 'string' });
  if (await main.count()) return main.first();
  if (await more.getAttribute('aria-expanded') !== 'true') await more.click();
  return scope.getByRole('menuitem', { name, exact: typeof name === 'string' });
}

/** Chooses what a new payment is for: nothing is chosen until someone does. */
export async function choosePaymentType(page: Page, type: string): Promise<void> {
  await page.getByRole('combobox', { name: 'What is this payment for?' }).selectOption(type);
}
