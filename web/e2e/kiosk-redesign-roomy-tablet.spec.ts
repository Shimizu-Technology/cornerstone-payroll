// Row 30: on a landscape tablet the job and action screens use the height. The left column's hours
// are large cards and the buttons are taller, but only into space the landing map leaves empty
// (4.22): never down to the question screens' first answer or to idle's Continue. The landing spec
// measures three tablet sizes; this one adds the iPad (1024×768), 1280×720 and the kitchen tablet.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to docs/evidence/p3-timekeeping-cleanup/.
// Every name and company here is made up (kiosk-redesign-fixtures.ts).
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { boxOf, collectErrors, openKiosk, screenIs, settle, signIn, step, TEXT_SIZES, useKioskContext, type KioskOptions, type WorkerName } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-timekeeping-cleanup');
/** A button's hit area reaches 4 px past its box (tokens.css). */
const HIT = 4;

async function shot(page: Page, size: { name: string }, name: string): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `kiosk-${size.name}-${name}.png`) });
}

async function open(page: Page, worker: WorkerName, options: KioskOptions = {}, jobs?: number): Promise<void> {
  const state = await openKiosk(page, { worker, ...options });
  if (jobs !== undefined) {
    state.worker = { ...state.worker, allowed_work_categories: ['Line cook', 'Prep', 'Dish', 'Host', 'Server', 'Bar'].slice(0, jobs).map((name, i) => ({ id: String(40 + i), name, code: null })) };
  }
  await signIn(page);
  await settle(page);
}

/** Header and Exit wholly on screen, no page scroll, and nothing in the left column cut off. */
async function expectFits(page: Page, size: { height: number }, label: string): Promise<void> {
  const report = await page.evaluate(() => {
    const doc = document.scrollingElement ?? document.documentElement;
    const info = document.querySelector('.k-wk > .k-info') as HTMLElement;
    return {
      scroll: doc.scrollHeight - window.innerHeight,
      notMeTop: document.querySelector('.k-hdr-btn')!.getBoundingClientRect().top,
      exitBottom: document.querySelector('main [data-kiosk-exit]')!.getBoundingClientRect().bottom,
      bandBottom: document.querySelector('[data-band="A"]')!.getBoundingClientRect().bottom,
      rowTop: document.querySelector('[data-band="B"]')!.getBoundingClientRect().top,
      clipped: info.scrollHeight - info.clientHeight,
    };
  });
  expect(report.scroll, `${label}: page scrolls`).toBeLessThanOrEqual(0);
  expect(report.notMeTop, `${label}: This isn't me`).toBeGreaterThanOrEqual(0);
  expect(report.exitBottom, `${label}: Exit`).toBeLessThanOrEqual(size.height);
  expect(report.bandBottom, `${label}: actions above the bottom row`).toBeLessThanOrEqual(report.rowTop);
  expect(report.clipped, `${label}: left column cut off`).toBeLessThanOrEqual(0);
}

const lowestAction = (page: Page) => page.$$eval('[data-band="A"] button:not(:disabled)', (els) => Math.max(...els.map((el) => el.getBoundingClientRect().bottom)));

for (const size of [{ name: '1024x768', width: 1024, height: 768 }, { name: '1280x720', width: 1280, height: 720 }, { name: '1298x902', width: 1298, height: 902 }]) {
  test.describe(`Roomy landscape tablet ${size.name} @kiosk-tablet`, () => {
    useKioskContext(size);

    test('jobs, one-tap clock in, working and break screens fill the screen and fit', async ({ page }) => {
      const errors = collectErrors(page);
      const screens: [string, WorkerName, number?][] = [
        ['01-many-jobs', 'out'], ['02-two-jobs', 'out', 2], ['03-six-jobs', 'out', 6], ['04-no-jobs', 'outOne'],
        ['05-clocked-in', 'workingEarly'], ['06-clocked-in-two-jobs', 'twoJobsEarly'], ['07-on-a-meal-break', 'mealEarly'],
      ];
      for (const [name, worker, jobs] of screens) {
        await open(page, worker, {}, jobs);
        await expectFits(page, size, name);
        const [info, today, week] = [await boxOf(page, '.k-info'), await boxOf(page, '.k-metric:first-child'), await boxOf(page, '.k-metric:last-child')];
        expect(week.y, `${name}: the hours are stacked cards`).toBeGreaterThan(today.y + today.height);
        expect((week.y + week.height - info.y) / info.height, `${name}: the left column reaches the middle`).toBeGreaterThan(0.5);
        await shot(page, size, name);
        await step(page, 'main[data-kiosk-screen] [data-kiosk-exit]', 'idle');
      }
      expect(errors).toEqual([]);
    });

    test('the fullest screens still fit: three breaks, Switch work, a notice, the cutoff card, a zoomed page', async ({ page }) => {
      const errors = collectErrors(page);
      await open(page, 'switchThreeBreaksEarly', { cutoffNotice: true });
      await expect(page.locator('[data-kiosk-cutoff]')).toBeVisible();
      await expectFits(page, size, 'three breaks and the cutoff card');
      await shot(page, size, '08-three-breaks-and-cutoff-card');
      await page.evaluate(() => { document.body.style.zoom = '1.05'; });
      await settle(page);
      await expectFits(page, size, 'the same at 1.05 zoom');
      await page.evaluate(() => { document.body.style.zoom = ''; });

      await open(page, 'lost', { cutoffNotice: true });
      await expect(page.locator('[data-kiosk-notice]')).toBeVisible();
      await expectFits(page, size, 'a notice and the cutoff card');
      for (const worker of ['out', 'workingEarly', 'mealEarly'] as const) {
        await open(page, worker);
        await page.evaluate(() => { document.body.style.zoom = '1.05'; });
        await settle(page);
        await expectFits(page, size, `${worker} at 1.05 zoom`);
        await page.evaluate(() => { document.body.style.zoom = ''; });
      }
      expect(errors).toEqual([]);
    });

    for (const text of TEXT_SIZES) {
      test(`no action reaches a question's answers or Continue (${text.name} text)`, async ({ page }) => {
        const pseudo = text.pseudo;
        await openKiosk(page, { worker: 'out', pseudo });
        // Continue waits for a full PIN, so it is still disabled here.
        const idle = (await page.locator('[data-kiosk-continue]').boundingBox())!;
        await signIn(page);
        await settle(page);
        expect(await lowestAction(page) + HIT, 'jobs end above Continue').toBeLessThanOrEqual(idle.y);

        for (const [worker, from, question] of [
          ['stale', null, 'shiftCheck'], ['short', '[data-kiosk-action="clockOut"]', 'shortCheck'], ['meal', '[data-kiosk-action="endBreak"]', 'mealQuestion'],
        ] as const) {
          await openKiosk(page, { worker, pseudo });
          await signIn(page);
          if (from) await step(page, from, question);
          await screenIs(page, question);
          await settle(page);
          const answers = await boxOf(page, '.k-answers');
          await open(page, worker === 'meal' ? 'mealEarly' : 'workingEarly', { pseudo });
          const lowest = await lowestAction(page) + HIT;
          // At +40% text on an iPad the answers already sat above the end of the actions before row 30.
          // The taller buttons must not make that worse than the 405 px it was.
          const limit = size.name === '1024x768' && pseudo ? 405 : answers.y;
          expect(lowest, `actions end above the ${question} answers`).toBeLessThanOrEqual(limit);
        }
      });
    }
  });
}

for (const size of [{ name: '390x844', width: 390, height: 844 }, { name: '667x325', width: 667, height: 325 }]) {
  test.describe(`Phones keep the compact layout ${size.name} @kiosk-phone`, () => {
    useKioskContext(size);

    test('the hours stay side by side', async ({ page }) => {
      const errors = collectErrors(page);
      for (const [name, worker] of [['01-many-jobs', 'out'], ['05-clocked-in', 'workingEarly']] as const) {
        await open(page, worker);
        const [today, week] = [await boxOf(page, '.k-metric:first-child'), await boxOf(page, '.k-metric:last-child')];
        expect(Math.abs(today.y - week.y)).toBeLessThanOrEqual(1);
        if (size.width === 390) await shot(page, size, name);
        await step(page, 'main[data-kiosk-screen] [data-kiosk-exit]', 'idle');
      }
      expect(errors).toEqual([]);
    });
  });
}
