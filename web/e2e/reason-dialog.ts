import { expect, type Locator, type Page } from '@playwright/test';

export const reasonDialogViewports = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];

export async function captureReasonDialog(page: Page, dialog: Locator, name: string) {
  await expect(dialog.getByRole('textbox')).toBeFocused();
  const width = page.viewportSize()!.width;
  const overflow = await dialog.evaluate(element => ({
    page: document.documentElement.scrollWidth - innerWidth,
    dialog: element.scrollWidth - element.clientWidth,
  }));
  expect(overflow.page).toBeLessThanOrEqual(0);
  expect(overflow.dialog).toBeLessThanOrEqual(0);
  if (process.env.REASON_DIALOG_EVIDENCE) {
    await page.screenshot({ path: `${process.env.REASON_DIALOG_EVIDENCE}/${name}-${width}.png`, animations: 'disabled' });
  }
}

export async function confirmTwice(button: Locator) {
  // Click twice in one turn, before React can render the busy state.
  await button.evaluate((element: HTMLButtonElement) => {
    element.click();
    element.click();
  });
}
