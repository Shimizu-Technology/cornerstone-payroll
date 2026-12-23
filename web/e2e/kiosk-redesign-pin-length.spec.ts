// PIN-only PINs from 4 digits (KioskPinLength): when a company allows PINs
// shorter than 6, or any PIN isn't 6 digits, the time clock takes 4 to 8 digits
// and waits for Continue, so 4-digit and 8-digit PINs both sign in. Every call
// is mocked; the PINs are made up.
import { expect, test } from '@playwright/test';
import { advance, collectErrors, openKiosk, screenIs, settle, tap, useKioskContext } from './kiosk-redesign-fixtures';

const SIZES = [
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1280x800', width: 1280, height: 800, tag: '@kiosk-tablet' },
  { name: '820x1180', width: 820, height: 1180, tag: '@kiosk-tablet' },
] as const;

for (const size of SIZES) {
  test.describe(`Time clock PIN length at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    for (const pin of ['5820', '58203917']) {
      test(`a ${pin.length}-digit PIN signs in with Continue`, async ({ page }) => {
        const errors = collectErrors(page);
        const state = await openKiosk(page, { worker: 'out', pinRange: { min: 4, max: 8 } });
        await screenIs(page, 'idle');
        await advance(page, 1_100);
        const continueButton = page.locator('[data-kiosk-continue]');

        for (const digit of pin) {
          await tap(page, `[data-key="${digit}"]`);
          await advance(page, 160);
        }
        await expect(page.locator('[data-dot="on"]')).toHaveCount(pin.length);
        await expect(continueButton).toBeEnabled();
        await expect(continueButton).toBeInViewport();
        // Nothing goes out until Continue, at any length.
        expect(state.calls.filter((call) => call.path === '/sessions')).toHaveLength(0);
        const fits = await page.evaluate(() => document.documentElement.scrollHeight <= window.innerHeight + 1);
        expect(fits).toBe(true);

        await settle(page);
        await tap(page, '[data-kiosk-continue]');
        await page.locator('main[data-kiosk-screen]:not([data-kiosk-screen="idle"])').waitFor();
        const sent = state.calls.filter((call) => call.path === '/sessions').map((call) => call.body?.pin);
        expect(sent).toEqual([pin]);
        expect(errors).toEqual([]);
      });
    }
  });
}
