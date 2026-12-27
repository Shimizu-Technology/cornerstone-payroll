// Time clock polish (walkthrough #17, PR-G), on a phone (390 px) and a tablet (1280 px):
// the header names a company once when its site shares the name, the manager's device
// control sits quietly in the header, out of the PIN column, the meal break is called "Lunch" on its button (W-B2), clock-out buttons point
// out (only Go back points left), and a success with Undo stays up 12 seconds, as long as Undo shows. Every step
// checks no sideways scroll and 44 px or larger controls.
//
// Set PRG_EVIDENCE=1 to write the screenshots to docs/evidence/pr-g-kiosk-polish/.
// Every name and company here is made up (kiosk-redesign-fixtures.ts).
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { advance, collectErrors, openKiosk, screenIs, settle, signIn, step, tap, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/pr-g-kiosk-polish');
const SIZES = [
  { name: '390', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1280', width: 1280, height: 800, tag: '@kiosk-tablet' },
] as const;

/** No sideways scroll anywhere, and every visible button at least 44 px each way. */
async function checkLayout(page: Page): Promise<void> {
  const report = await page.evaluate(() => {
    const doc = document.documentElement;
    const overflow = doc.scrollWidth - doc.clientWidth;
    const main = document.querySelector('main[data-kiosk-screen]') as HTMLElement | null;
    const mainOverflow = main ? main.scrollWidth - main.clientWidth : 0;
    const small = [...document.querySelectorAll<HTMLElement>('main button')]
      .filter((el) => el.getAttribute('aria-hidden') !== 'true' && el.offsetParent !== null)
      .map((el) => ({ label: (el.textContent ?? '').trim().slice(0, 40), ...el.getBoundingClientRect().toJSON() }))
      .filter((r) => r.height < 44 || r.width < 44)
      .map((r) => `${r.label} ${Math.round(r.width)}x${Math.round(r.height)}`);
    return { overflow, mainOverflow, small };
  });
  expect(report.overflow, 'page scrolls sideways').toBe(0);
  expect(report.mainOverflow, 'screen scrolls sideways').toBeLessThanOrEqual(0);
  expect(report.small, 'controls under 44 px').toEqual([]);
}

async function shot(page: Page, size: string, name: string, { wait = true } = {}): Promise<void> {
  // Past the forward lock, so the buttons show at full strength.
  if (wait) await settle(page);
  await checkLayout(page);
  if (process.env.PRG_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `${size}-kiosk-${name}.png`) });
}

const icon = (page: Page, selector: string) => page.locator(`${selector} svg.k-i`).first();

for (const size of SIZES) {
  test.describe(`Time clock polish at ${size.width}x${size.height} ${size.tag}`, () => {
    useKioskContext(size);

    test('a site named like its company shows once, and the manager control is quiet, in the header', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { siteName: 'Harbor Finch Kitchen' });
      await screenIs(page, 'idle');
      await expect(page.locator('.k-hdr-name')).toHaveText('Harbor Finch Kitchen · Counter Tablet');
      const link = page.locator('[data-kiosk-device-switch]');
      await expect(link).toBeVisible();
      await expect(link).toHaveAccessibleName('Managers: switch time clock');
      // In the header, out of the worker's PIN column, and quiet: no outline and no fill.
      await expect(page.locator('header.k-hdr [data-kiosk-device-switch]')).toHaveCount(1);
      await expect(page.locator('main')).not.toContainText(/switch/i);
      const look = await link.evaluate((el) => {
        const s = getComputedStyle(el);
        const box = el.getBoundingClientRect();
        return { bg: s.backgroundColor, border: s.borderTopColor, height: box.height, width: box.width };
      });
      expect(look).toMatchObject({ bg: 'rgba(0, 0, 0, 0)', border: 'rgba(0, 0, 0, 0)' });
      expect(look.height).toBeGreaterThanOrEqual(44);
      expect(look.width).toBeGreaterThanOrEqual(44);
      await tap(page, '[data-key="1"]');
      await expect(link).toBeHidden();
      await shot(page, size.name, '01-idle-header-switch');
      expect(errors).toEqual([]);
    });

    test('Lunch naming, clock-out icons, and a 12 second Undo', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'short' });
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-action="startMealBreak"]')).toContainText('Lunch');
      await expect(page.locator('main')).not.toContainText(/meal break/i);
      await expect(icon(page, '[data-kiosk-action="clockOut"]')).toHaveAttribute('data-icon', 'out');
      await shot(page, size.name, '02-worker-actions');

      await step(page, '[data-kiosk-action="clockOut"]', 'shortCheck');
      await expect(icon(page, '[data-kiosk-answer="anyway"]')).toHaveAttribute('data-icon', 'out');
      await expect(icon(page, '[data-kiosk-answer="back"]')).toHaveAttribute('data-icon', 'left');
      await shot(page, size.name, '03-short-shift');

      await step(page, '[data-kiosk-answer="anyway"]', 'success');
      await expect(page.locator('[data-kiosk-undo]')).toBeVisible();
      // Up as long as Undo is offered: 12 s from the recorded punch (round 1, N2).
      await expect(page.locator('main')).toContainText('This screen closes in 12 seconds');
      await shot(page, size.name, '04-success-undo', { wait: false });
      // Still up, with Undo, after the old 5 s.
      await advance(page, 6_000);
      await screenIs(page, 'success');
      await expect(page.locator('[data-kiosk-undo]')).toBeVisible();
      await advance(page, 6_500);
      await screenIs(page, 'idle');
      expect(errors).toEqual([]);
    });

    test('on a meal break: Go home points out, and the question says meal break', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'meal' });
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(icon(page, '[data-kiosk-action="endBreakOut"]')).toHaveAttribute('data-icon', 'out');
      await expect(icon(page, '[data-kiosk-action="endBreak"]')).toHaveAttribute('data-icon', 'right');
      await shot(page, size.name, '05-on-meal-break');

      await step(page, '[data-kiosk-action="endBreakOut"]', 'mealQuestion');
      await expect(page.locator('main[data-kiosk-screen] h1').first()).toHaveText('Were you fully off duty for your whole lunch?');
      await shot(page, size.name, '06-meal-question');
      expect(errors).toEqual([]);
    });
  });
}
