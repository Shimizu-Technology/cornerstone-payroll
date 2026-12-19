// The short-shift check counts paid time, like the screen before it. Made-up data only.
// Set CAPTURE_EVIDENCE=1 to write docs/evidence/p3-dec20-timekeeping/.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { collectErrors, openKiosk, screenIs, settle, signIn, step, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-dec20-timekeeping');

for (const size of [
  { width: 390, height: 844, tag: '@kiosk-phone' },
  { width: 1280, height: 720, tag: '@kiosk-tablet' },
]) {
  test.describe(`Short shift after a meal at ${size.width}x${size.height} ${size.tag}`, () => {
    useKioskContext(size);

    test('asks with the same 4 minutes Today shows', async ({ page }) => {
      const shot = async (name: string) => {
        await settle(page);
        if (process.env.CAPTURE_EVIDENCE === '1') await page.screenshot({ path: path.join(EVIDENCE_DIR, `${size.width}-${name}.png`) });
      };
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'shortAfterMeal' });
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-since]')).toContainText('0:04:');
      await shot('05-kiosk-paid-time');
      await step(page, '[data-kiosk-action="clockOut"]', 'shortCheck');
      await expect(page.getByRole('heading', { name: 'This shift is only 4 min.' })).toBeVisible();
      await shot('06-kiosk-short-shift');
      expect(errors).toEqual([]);
    });
  });
}
