// AIRE PIN carry-over on the time clock: while AIRE PINs (4 to 8 digits) can still
// sign in, PIN only takes any length from 4 to 8 and waits for Continue. Nothing
// submits by itself at 6. Every call is mocked; the PINs are made up.
//
// Set LEGACY_PIN_EVIDENCE=1 to write screenshots to evidence/aire-kiosk-pin-carryover/.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { advance, collectErrors, openKiosk, screenIs, settle, tap, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../evidence/aire-kiosk-pin-carryover');
const SIZES = [
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1180x820', width: 1180, height: 820, tag: '@kiosk-tablet' },
  { name: '820x1180', width: 820, height: 1180, tag: '@kiosk-tablet' },
] as const;

for (const size of SIZES) {
  test.describe(`Time clock with AIRE PINs at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    test('a 4-digit PIN signs in with Continue, and the keypad stops at 8', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page, { worker: 'out', pinRange: { min: 4, max: 8 } });
      await screenIs(page, 'idle');
      await advance(page, 1_100);
      const continueButton = page.locator('[data-kiosk-continue]');

      for (const digit of '482') {
        await tap(page, `[data-key="${digit}"]`);
        await advance(page, 160);
      }
      await expect(continueButton).toBeDisabled();
      await tap(page, '[data-key="6"]');
      await advance(page, 160);
      await expect(continueButton).toBeEnabled();
      await expect(page.locator('[data-dot="on"]')).toHaveCount(4);
      // No page scroll, and the keypad and Continue stay on screen.
      const fits = await page.evaluate(() => document.documentElement.scrollHeight <= window.innerHeight + 1);
      expect(fits).toBe(true);
      await expect(continueButton).toBeInViewport();
      if (process.env.LEGACY_PIN_EVIDENCE === '1') {
        await page.screenshot({ path: path.join(EVIDENCE_DIR, `kiosk-4-digits-${size.name}.png`) });
      }

      // Nothing was sent yet: six digits never auto-submit either.
      for (const digit of '91') {
        await tap(page, `[data-key="${digit}"]`);
        await advance(page, 160);
      }
      expect(state.calls.filter((call) => call.path === '/sessions')).toHaveLength(0);
      for (const digit of '357') {
        await tap(page, `[data-key="${digit}"]`);
        await advance(page, 160);
      }
      await expect(page.locator('[data-dot="on"]')).toHaveCount(8);
      if (process.env.LEGACY_PIN_EVIDENCE === '1') {
        await page.screenshot({ path: path.join(EVIDENCE_DIR, `kiosk-8-digits-${size.name}.png`) });
      }

      // Back to 4 and sign in.
      for (let i = 0; i < 4; i += 1) {
        await tap(page, '[data-key="delete"]');
        await advance(page, 160);
      }
      await expect(page.locator('[data-dot="on"]')).toHaveCount(4);
      await settle(page);
      await tap(page, '[data-kiosk-continue]');
      await page.locator('main[data-kiosk-screen]:not([data-kiosk-screen="idle"])').waitFor();
      const sent = state.calls.filter((call) => call.path === '/sessions').map((call) => call.body?.pin);
      expect(sent).toEqual(['4826']);
      expect(errors).toEqual([]);
    });
  });
}
