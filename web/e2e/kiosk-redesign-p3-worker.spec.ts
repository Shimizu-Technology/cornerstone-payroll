// Polish at the shared time clock: the manager's device control is out of the
// PIN flow, "I stopped earlier" sits with Clock out and only when there is an earlier minute, the
// other job is named on the button, tablets use their height, and the kiosk calls nothing but its
// own API. Every name and company here is made up (kiosk-redesign-fixtures.ts).
//
// Set P3W_EVIDENCE=1 to write the screenshots to docs/evidence/p3-worker-phone-kiosk/.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { collectErrors, openKiosk, screenIs, settle, signIn, step, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-worker-phone-kiosk');
const SIZES = [
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1024x768', width: 1024, height: 768, tag: '@kiosk-tablet' },
  { name: '1280x720', width: 1280, height: 720, tag: '@kiosk-tablet' },
] as const;

async function shot(page: Page, size: string, name: string): Promise<void> {
  await settle(page);
  if (process.env.P3W_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `kiosk-${size}-${name}.png`) });
}

const box = async (page: Page, selector: string) => (await page.locator(selector).boundingBox())!;

for (const size of SIZES) {
  test.describe(`Time clock P3 polish at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    test('the PIN screen fills the height, with the manager control only in the header', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'twoJobsEarly' });
      await screenIs(page, 'idle');
      await expect(page.locator('header [data-kiosk-device-switch]')).toBeVisible();
      await expect(page.locator('main')).not.toContainText(/switch time clock/i);
      await shot(page, size.name, '01-pin');

      for (const zoom of ['1', '1.05']) {
        await page.evaluate((value) => { document.body.style.zoom = value; }, zoom);
        const header = await box(page, '.k-hdr');
        const first = await box(page, '[data-key="1"]');
        const help = await box(page, '.k-help');
        expect(header.y, `header at ${zoom}`).toBeGreaterThanOrEqual(0);
        expect(first.y, `first key row at ${zoom}`).toBeGreaterThanOrEqual(header.y + header.height);
        expect(help.y + help.height, `help line at ${zoom}`).toBeLessThanOrEqual(size.height);
        if (size.tag === '@kiosk-tablet') expect(first.height, 'tablet key height').toBeGreaterThanOrEqual(80);
      }
      expect(errors).toEqual([]);
    });

    test('names the only other job, and pairs I stopped earlier with Clock out', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'twoJobsEarly' });
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-action="switchWork"]')).toContainText('Switch to Prep');
      await expect(page.locator('.k-out-pair [data-kiosk-action="clockOut"] + [data-kiosk-action="stoppedEarlier"]')).toBeVisible();
      const out = await box(page, '[data-kiosk-action="clockOut"]');
      const early = await box(page, '[data-kiosk-action="stoppedEarlier"]');
      expect(out.width * out.height).toBeGreaterThan(early.width * early.height);
      const exit = await box(page, 'main [data-kiosk-exit]');
      expect(exit.y + exit.height).toBeLessThanOrEqual(size.height);
      await shot(page, size.name, '02-clocked-in-two-jobs');

      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await expect(page.locator('[data-kiosk-switch-tile]')).toHaveCount(1);
      await shot(page, size.name, '03-switch-to-the-other-job');
      expect(errors).toEqual([]);
    });

    test('more jobs keep the picker, and a break pairs it with going home', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'switchEarly' });
      await signIn(page);
      await expect(page.locator('[data-kiosk-action="switchWork"]')).toContainText('Switch work');
      await shot(page, size.name, '04-clocked-in-many-jobs');

      await openKiosk(page, { worker: 'mealEarly' });
      await signIn(page);
      await expect(page.locator('.k-out-pair [data-kiosk-action="endBreakOut"] + [data-kiosk-action="stoppedEarlier"]')).toBeVisible();
      await shot(page, size.name, '05-on-a-meal-break');
      expect(errors).toEqual([]);
    });

    test('hides I stopped earlier until there is an earlier minute, on the actions and the short-shift check', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'justClockedIn' });
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-action="clockOut"]')).toBeVisible();
      await expect(page.locator('[data-kiosk-action="stoppedEarlier"]')).toHaveCount(0);
      await shot(page, size.name, '06-just-clocked-in');
      await step(page, '[data-kiosk-action="clockOut"]', 'shortCheck');
      await expect(page.locator('[data-kiosk-answer="stopped-earlier"]')).toHaveCount(0);
      expect(errors).toEqual([]);
    });

    // A staff page's live-updates ticket has no place here: a time clock has no staff sign-in, so it would only fail.
    test('calls only the time clock API, and nothing is refused', async ({ page }) => {
      const calls: string[] = [];
      const refused: string[] = [];
      page.on('request', (request) => {
        const { pathname } = new URL(request.url());
        if (pathname.startsWith('/api/')) calls.push(pathname);
      });
      page.on('response', (response) => { if (response.status() === 401) refused.push(response.url()); });
      await openKiosk(page, { worker: 'twoJobsEarly' });
      await signIn(page);
      await screenIs(page, 'worker');
      await step(page, 'main [data-kiosk-exit]', 'idle');
      expect(calls.length).toBeGreaterThan(0);
      expect(calls.filter((call) => !call.startsWith('/api/v1/kiosk/'))).toEqual([]);
      expect(refused).toEqual([]);
    });
  });
}
