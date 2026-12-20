// Dec 19 walkthrough review (Videos 04, 08, 09): on a landscape tablet the worker screens ran
// taller than the window, so "Exit · Change nothing" sat under the bottom edge and scrolling to
// it pushed the header ("This isn't me") off the top. On every main action screen, at the tablet
// sizes the kitchen tablet uses and on a phone, the header and Exit must both be wholly on
// screen with no page scroll.
//
// Set WT2B_EVIDENCE=1 to write screenshots to docs/evidence/wt2b-kiosk-totals-viewport/.
// Every name and company here is made up (kiosk-redesign-fixtures.ts).
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { collectErrors, openKiosk, screenIs, settle, signIn, step, useKioskContext, type WorkerName } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/wt2b-kiosk-totals-viewport');
const SIZES = [
  { name: '1024x768', width: 1024, height: 768, tag: '@kiosk-tablet' },
  { name: '1280x720', width: 1280, height: 720, tag: '@kiosk-tablet' },
  { name: '1280x800', width: 1280, height: 800, tag: '@kiosk-tablet' },
  { name: '1180x820', width: 1180, height: 820, tag: '@kiosk-tablet @kiosk-ipad' },
  // The walkthrough's kitchen-tablet frame (Videos 04, 08, 09).
  { name: '1298x902', width: 1298, height: 902, tag: '@kiosk-tablet' },
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
] as const;
const EVIDENCE_SIZES = new Set(['1024x768', '1280x720', '390x844']);

/** The header's "This isn't me" and the bottom Exit are both wholly inside the window, and nothing scrolls. */
async function expectFits(page: Page, size: { name: string; width: number; height: number }, screen: string): Promise<void> {
  await settle(page);
  const report = await page.evaluate(() => {
    const doc = document.scrollingElement ?? document.documentElement;
    const rect = (sel: string) => {
      const el = document.querySelector(sel);
      return el ? el.getBoundingClientRect().toJSON() as DOMRect : null;
    };
    return {
      scrollY: window.scrollY,
      pageScroll: doc.scrollHeight - window.innerHeight,
      header: rect('.k-hdr'),
      notMe: rect('.k-hdr-btn'),
      exit: rect('main[data-kiosk-screen] [data-kiosk-exit]'),
    };
  });
  const label = `${screen} at ${size.name}`;
  expect(report.pageScroll, `${label}: page scrolls`).toBeLessThanOrEqual(0);
  expect(report.scrollY, `${label}: page scrolled`).toBe(0);
  expect(report.header, `${label}: header`).not.toBeNull();
  expect(report.header!.top, `${label}: header top`).toBeGreaterThanOrEqual(0);
  expect(report.notMe, `${label}: This isn't me`).not.toBeNull();
  expect(report.notMe!.top, `${label}: This isn't me top`).toBeGreaterThanOrEqual(0);
  expect(report.exit, `${label}: Exit`).not.toBeNull();
  expect(report.exit!.top, `${label}: Exit top`).toBeGreaterThanOrEqual(0);
  expect(report.exit!.bottom, `${label}: Exit bottom`).toBeLessThanOrEqual(size.height);
}

async function shot(page: Page, size: { name: string }, name: string): Promise<void> {
  if (process.env.WT2B_EVIDENCE !== '1' || !EVIDENCE_SIZES.has(size.name)) return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `${size.name}-${name}.png`) });
}

const SCREENS: { name: string; worker: WorkerName }[] = [
  { name: '01-clocked-out-jobs', worker: 'out' },
  { name: '02-clocked-in-switch-and-stopped-earlier', worker: 'switchEarly' },
  { name: '03-after-unpaid-meal', worker: 'workingAfterMeal' },
  { name: '04-on-meal-break', worker: 'mealEarly' },
];

for (const size of SIZES) {
  test.describe(`Kiosk screens fit the window at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    for (const screen of SCREENS) {
      test(`${screen.name}: header and Exit on screen, no scroll`, async ({ page }) => {
        const errors = collectErrors(page);
        await openKiosk(page, { worker: screen.worker });
        await signIn(page);
        await screenIs(page, 'worker');
        await expectFits(page, size, screen.name);
        await shot(page, size, screen.name);
        expect(errors).toEqual([]);
      });
    }

    // The walkthrough recorder zooms the app's <body> (about 1.05); Chrome then scaled 100dvh with
    // the zoom and the frame ran past the window. Scrolling Exit into view (as a click does) must
    // not push the header off either.
    test('zoomed page: header and Exit on screen, and scrolling to Exit moves nothing', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'workingAfterMeal' });
      await page.evaluate(() => { document.body.style.zoom = '1.05'; });
      await signIn(page);
      await screenIs(page, 'worker');
      await expectFits(page, size, 'zoomed worker');
      await page.locator('main[data-kiosk-screen] [data-kiosk-exit]').scrollIntoViewIfNeeded();
      await page.locator('[data-kiosk-action="switchWork"]').scrollIntoViewIfNeeded();
      await expectFits(page, size, 'zoomed worker after scrolling to Exit');
      expect(await page.locator('.kiosk').evaluate((el) => el.scrollTop)).toBe(0);
      expect(errors).toEqual([]);
    });

    test('Switch work confirmation with one other job: header and Exit on screen, no scroll', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'twoJobsEarly' });
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await page.locator('[data-kiosk-switch-confirm]').waitFor();
      await expectFits(page, size, 'switch work confirmation');
      expect(errors).toEqual([]);
    });

    test('Switch work and I stopped earlier screens: header and Exit on screen, no scroll', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'switchEarly' });
      await signIn(page);
      await screenIs(page, 'worker');
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await expectFits(page, size, 'switch work');
      await shot(page, size, '05-switch-work');
      await step(page, 'main[data-kiosk-screen] [data-kiosk-exit]', 'idle');

      await signIn(page);
      await screenIs(page, 'worker');
      await step(page, '[data-kiosk-action="stoppedEarlier"]', 'stoppedEarlier');
      await expectFits(page, size, 'stopped earlier');
      await shot(page, size, '06-stopped-earlier');
      expect(errors).toEqual([]);
    });
  });
}
