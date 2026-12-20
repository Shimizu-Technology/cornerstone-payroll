// "I stopped earlier" at the shared time clock (AP-2b), on a phone (390 px) and a tablet
// (1280 px): the entry button, the time picker, the break-end variant with the lunch
// question, the confirmation and the saved screen. Every step checks no sideways scroll and
// 44 px or larger controls, and after the save no screen says nothing was changed.
//
// Set AP2B_EVIDENCE=1 to write the screenshots to docs/evidence/ap2b-kiosk-stopped-earlier/.
// Every name and company here is made up (kiosk-redesign-fixtures.ts).
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { advance, collectErrors, openKiosk, screenIs, settle, signIn, step, tap, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/ap2b-kiosk-stopped-earlier');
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
    const small = [...document.querySelectorAll<HTMLElement>('main button, [data-kiosk-still-here] button')]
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

async function shot(page: Page, size: string, name: string): Promise<void> {
  // Past the forward lock, so the buttons show at full strength.
  await settle(page);
  await checkLayout(page);
  if (process.env.AP2B_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `${size}-kiosk-${name}.png`) });
}

const heading = (page: Page) => page.locator('main[data-kiosk-screen] h1').first();

for (const size of SIZES) {
  test.describe(`I stopped earlier at ${size.width}x${size.height} ${size.tag}`, () => {
    useKioskContext(size);

    test('clocked in: picks an earlier stop, saves it for review, and Done never says nothing changed', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page, { worker: 'workingEarly' });
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-action="stoppedEarlier"]')).toBeVisible();
      await shot(page, size.name, '01-working-entry');

      await step(page, '[data-kiosk-action="stoppedEarlier"]', 'stoppedEarlier');
      await expect(heading(page)).toHaveText('When did you stop working?');
      await expect(page.locator('[data-kiosk-early-value="stop"] .k-clock')).toHaveText('9:00 AM');
      await shot(page, size.name, '02-time-picker');

      await step(page, '[data-kiosk-early-step="hrDown"]');
      await step(page, '[data-kiosk-early-step="tenDown"]');
      await expect(page.locator('[data-kiosk-early-value="stop"] .k-clock')).toHaveText('7:50 AM');
      await step(page, '[data-kiosk-early-next]');
      await expect(heading(page)).toHaveText('Save this stop time?');
      await shot(page, size.name, '03-confirm');

      await step(page, '[data-kiosk-early-save]');
      await expect(heading(page)).toContainText("Saved. You're clocked out at 7:50 AM.");
      const sent = state.calls.find((c) => c.path === '/shifts/201/stopped_earlier');
      expect(sent?.body).toMatchObject({ clocked_out_at: '2026-12-06T21:50:00.000Z' });
      expect(sent?.body?.break_ended_at).toBeUndefined();
      await expect(page.locator('body')).not.toContainText('Undo');
      await shot(page, size.name, '04-saved');

      await step(page, '[data-kiosk-early-done]', 'idle');
      await expect(page.locator('body')).not.toContainText(/Nothing was (changed|saved)/);
      await shot(page, size.name, '05-done-idle');
      expect(errors).toEqual([]);
    });

    test('on a lunch: break end, the lunch question, then the stop, saved together', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page, { worker: 'mealEarly' });
      await signIn(page);
      await screenIs(page, 'worker');
      await shot(page, size.name, '06-on-break-entry');

      await step(page, '[data-kiosk-action="stoppedEarlier"]', 'stoppedEarlier');
      await expect(heading(page)).toHaveText('When did your break end?');
      await expect(page.locator('[data-kiosk-early-value="break"] .k-clock')).toHaveText('6:30 AM');
      await shot(page, size.name, '07-break-end-picker');

      await step(page, '[data-kiosk-early-step="tenUp"]');
      await step(page, '[data-kiosk-early-next]');
      await expect(heading(page)).toHaveText('Were you completely off duty for your entire meal break?');
      await shot(page, size.name, '08-meal-question');

      await step(page, '[data-kiosk-answer="no-work"]');
      await expect(heading(page)).toHaveText('When did you stop working?');
      await step(page, '[data-kiosk-early-step="hrDown"]');
      await step(page, '[data-kiosk-early-next]');
      await expect(page.locator('[data-kiosk-early-confirm="break"]')).toHaveText('Break ended: 6:40 AM');
      await expect(page.locator('[data-kiosk-early-confirm="stop"]')).toHaveText('Stopped working: 8:00 AM');
      await shot(page, size.name, '09-break-confirm');

      await step(page, '[data-kiosk-early-save]');
      await expect(heading(page)).toContainText("Saved. You're clocked out at 8:00 AM.");
      const sent = state.calls.find((c) => c.path === '/shifts/201/stopped_earlier');
      expect(sent?.body).toMatchObject({
        break_id: '88', break_ended_at: '2026-12-06T20:40:00.000Z', clocked_out_at: '2026-12-06T22:00:00.000Z', fully_relieved: true,
      });
      await shot(page, size.name, '10-break-saved');

      // Left alone, Still here opens and then the screen closes: it says the stop time is saved.
      await advance(page, 46_000);
      await expect(page.locator('[data-kiosk-still-here]')).toBeVisible();
      await expect(page.locator('body')).not.toContainText(/Nothing was (changed|saved)/);
      await advance(page, 25_000);
      await screenIs(page, 'idle');
      await expect(page.locator('body')).not.toContainText(/Nothing was (changed|saved)/);
      expect(errors).toEqual([]);
    });

    test('the stale-shift and short-shift checks offer it beside their answers', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'staleEarly' });
      await signIn(page);
      await screenIs(page, 'shiftCheck');
      await expect(page.locator('[data-kiosk-answer="still_working"]')).toBeVisible();
      await expect(page.locator('[data-kiosk-answer="stopped-earlier"]')).toBeVisible();
      await shot(page, size.name, '11-stale-check-entry');
      await step(page, '[data-kiosk-answer="stopped-earlier"]', 'stoppedEarlier');
      await expect(heading(page)).toHaveText('When did you stop working?');

      await openKiosk(page, { worker: 'shortEarly' });
      await signIn(page);
      await step(page, '[data-kiosk-action="clockOut"]', 'shortCheck');
      await expect(page.locator('[data-kiosk-answer="anyway"]')).toBeVisible();
      await shot(page, size.name, '12-short-check-entry');
      await step(page, '[data-kiosk-answer="stopped-earlier"]', 'stoppedEarlier');
      await expect(heading(page)).toHaveText('When did you stop working?');
      expect(errors).toEqual([]);
    });

    test('with a busy band A (Switch work, three breaks) it stays paired with Clock out', async ({ page }) => {
      const errors = collectErrors(page);
      for (const [worker, name] of [['switchEarly', '13-switch-entry'], ['threeBreaksEarly', '14-three-breaks-entry']] as const) {
        await openKiosk(page, { worker });
        await signIn(page);
        await screenIs(page, 'worker');
        const entry = page.locator('[data-kiosk-action="stoppedEarlier"]');
        await expect(entry).toBeVisible();
        // The end of Clock out's row, and the smaller of the two.
        const out = (await page.locator('[data-kiosk-action="clockOut"]').boundingBox())!;
        const early = (await entry.boundingBox())!;
        expect(Math.abs(early.y - out.y)).toBeLessThanOrEqual(1);
        expect(early.x).toBeGreaterThan(out.x + out.width);
        expect(early.width).toBeLessThan(out.width);
        await shot(page, size.name, name);
        await step(page, '[data-kiosk-action="stoppedEarlier"]', 'stoppedEarlier');
        await expect(heading(page)).toHaveText('When did you stop working?');
      }
      expect(errors).toEqual([]);
    });

    test('"This isn\'t me" after a save never says nothing was saved', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'workingEarly' });
      await signIn(page);
      await step(page, '[data-kiosk-action="stoppedEarlier"]', 'stoppedEarlier');
      await step(page, '[data-kiosk-early-step="hrDown"]');
      await step(page, '[data-kiosk-early-next]');
      await step(page, '[data-kiosk-early-save]');
      await expect(heading(page)).toContainText('Saved.');
      await settle(page);
      await tap(page, '.k-hdr-btn');
      await screenIs(page, 'idle');
      await expect(page.locator('body')).not.toContainText(/Nothing was (changed|saved)/);
      expect(errors).toEqual([]);
    });
  });
}
