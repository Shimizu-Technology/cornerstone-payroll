// The shared time clock never shows a typed PIN digit: each one is a filled dot at once, with no
// brief reveal and no "show PIN" control. The key's pressed state and the dot count are the
// feedback, and screen readers hear only how many digits are in.
//
// The fake clock is paused and these tests never advance it between a tap and its checks, so a
// digit shown for any length of time would still be on screen and fail them.
//
// Set ROW62_EVIDENCE=1 to write the screenshots to docs/evidence/p3-row62-kiosk-pin-masking/.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { advance, boxOf, centerOf, collectErrors, openKiosk, screenIs, tap, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-row62-kiosk-pin-masking');
const SIZES = [
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1024x768', width: 1024, height: 768, tag: '@kiosk-tablet' },
  { name: '1280x720', width: 1280, height: 720, tag: '@kiosk-tablet' },
] as const;
/** Made-up digits, not a whole PIN. */
const DIGITS = ['4', '8', '2'] as const;

/** One read with no waiting or retrying: what's on the page right now. */
const readDots = (page: Page) => page.evaluate(() => {
  const count = (state: string) => document.querySelectorAll(`[data-dot="${state}"]`).length;
  return {
    reveal: count('reveal'),
    on: count('on'),
    off: count('off'),
    text: document.querySelector('[data-kiosk-dots]')?.textContent,
    live: document.querySelector('[data-kiosk-live]')?.textContent,
  };
});

const masked = (entered: number) => ({
  reveal: 0, on: entered, off: 6 - entered, text: '', live: `${entered} of 6 digits entered`,
});

for (const size of SIZES) {
  test.describe(`Time clock PIN masking at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    test('each digit is a dot at once, and the key shows the press', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'out' });
      await screenIs(page, 'idle');
      await advance(page, 1_100);
      const keyBefore = await boxOf(page, '[data-key="5"]');
      expect(await readDots(page)).toEqual(masked(0));

      for (const [i, digit] of DIGITS.entries()) {
        await tap(page, `[data-key="${digit}"]`);
        expect(await readDots(page), `after ${i + 1} taps`).toEqual(masked(i + 1));
      }
      // No control offers to show the PIN, and the PIN is in no field.
      await expect(page.getByRole('button', { name: /show|reveal|peek|hide/i })).toHaveCount(0);
      await expect(page.locator('main input')).toHaveCount(0);

      // Hold a key down: the key itself shows the press, and nothing moves.
      const key = page.locator('[data-key="5"]');
      const resting = await key.evaluate((el) => getComputedStyle(el).boxShadow);
      const point = centerOf(keyBefore);
      await page.mouse.move(point.x, point.y);
      await page.mouse.down();
      await expect(key).toHaveClass(/\bk-pressed\b/);
      expect(await key.evaluate((el) => getComputedStyle(el).boxShadow), 'the pressed look').not.toBe(resting);
      expect(await boxOf(page, '[data-key="5"]')).toEqual(keyBefore);
      expect(await readDots(page)).toEqual(masked(3));
      if (process.env.ROW62_EVIDENCE === '1') {
        await page.screenshot({ path: path.join(EVIDENCE_DIR, `${size.name}-pin-partly-entered.png`) });
      }
      // Sliding off lets the key go without typing anything.
      await page.mouse.move(1, 1);
      await page.mouse.up();
      await expect(key).not.toHaveClass(/\bk-pressed\b/);
      expect(await readDots(page)).toEqual(masked(3));

      // Delete takes one dot away at once; Erase all takes the rest.
      await tap(page, '[data-key="delete"]');
      expect(await readDots(page)).toEqual(masked(2));
      await tap(page, '[data-key="erase"]');
      expect(await readDots(page)).toEqual(masked(0));
      expect(errors).toEqual([]);
    });
  });
}
