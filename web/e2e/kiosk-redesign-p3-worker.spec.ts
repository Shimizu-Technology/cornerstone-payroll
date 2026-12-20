// Polish at the shared time clock: the manager's device control is out of the
// PIN flow, "I stopped earlier" sits with Clock out and only when there is an earlier minute, the
// other job is named on the button, tablets use their height, and the kiosk calls nothing but its
// own API. Every name and company here is made up (kiosk-redesign-fixtures.ts).
//
// Set P3W_EVIDENCE=1 to write the screenshots to docs/evidence/p3-worker-phone-kiosk/, and
// P3R35_EVIDENCE=1 for the Switch work ones in docs/evidence/p3-row35-switch-work-confirm/.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { advance, collectErrors, openKiosk, screenIs, settle, signIn, step, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-worker-phone-kiosk');
const SWITCH_EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-row35-switch-work-confirm');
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

async function switchShot(page: Page, size: string, name: string): Promise<void> {
  await settle(page);
  if (process.env.P3R35_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(SWITCH_EVIDENCE_DIR, `kiosk-${size}-${name}.png`) });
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

      expect(errors).toEqual([]);
    });

    test('with one other job, Switch to Prep asks first: Cancel goes back, Switch saves', async ({ page }) => {
      const errors = collectErrors(page);
      const switches: string[] = [];
      page.on('request', (request) => { if (request.url().includes('/category_switches')) switches.push(request.method()); });
      await openKiosk(page, { worker: 'twoJobsEarly' });
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await expect(page.locator('main h1')).toHaveText('Switch to Prep?');
      await expect(page.locator('[data-kiosk-switch-confirm]')).toHaveText(/^Line cook ends at 9:0\d AM and Prep starts now\.$/);
      await expect(page.locator('[data-kiosk-answer="switch"]')).toHaveText('Switch');
      await expect(page.locator('[data-kiosk-answer="cancel"]')).toHaveText('Cancel');
      await expect(page.locator('[data-kiosk-switch-tiles]')).toHaveCount(0);
      await switchShot(page, size.name, '01-two-jobs-confirm');

      await step(page, '[data-kiosk-answer="cancel"]', 'worker');
      expect(switches).toEqual([]);

      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await step(page, '[data-kiosk-answer="switch"]');
      await expect(page.locator('main h1')).toContainText("You're now working on Prep.");
      expect(switches).toEqual(['POST']);
      await switchShot(page, size.name, '02-two-jobs-switched');
      expect(errors).toEqual([]);
    });

    // The landing map's rule (4.22) for Cancel: nothing on the actions screen sits where it was tapped.
    test('Cancel lands on nothing the actions screen can tap', async ({ page }) => {
      await openKiosk(page, { worker: 'twoJobsEarly' });
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await settle(page);
      const cancel = await step(page, '[data-kiosk-answer="cancel"]', 'worker');
      // Each button's hit area reaches 4 px past its box.
      const under = await page.locator('.kiosk button:visible').evaluateAll((els, c) => els.filter((el) => {
        const r = el.getBoundingClientRect();
        return r.left - 4 < c.x + c.width && r.right + 4 > c.x && r.top - 4 < c.y + c.height && r.bottom + 4 > c.y;
      }).map((el) => el.textContent), cancel);
      expect(under).toEqual([]);
    });

    test('on the first-minute wait, the buttons stay put when it ends', async ({ page }) => {
      await openKiosk(page, { worker: 'twoJobsWait' });
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      const go = page.locator('[data-kiosk-answer="switch"]');
      await expect(go).toBeDisabled();
      await expect(page.locator('[data-kiosk-switch-wait]')).toBeVisible();
      const before = await box(page, '[data-kiosk-answer="switch"]');
      await switchShot(page, size.name, '04-two-jobs-first-minute-wait');
      await advance(page, 36_000);
      await expect(page.locator('[data-kiosk-switch-wait]')).toHaveCount(0);
      await expect(go).toBeEnabled();
      expect(await box(page, '[data-kiosk-answer="switch"]')).toEqual(before);
    });

    test('with three jobs, Switch work still opens the job list', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'threeJobs' });
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await expect(page.locator('main h1')).toHaveText('What are you working on now?');
      await expect(page.locator('[data-kiosk-switch-tile]')).toHaveCount(2);
      await expect(page.locator('[data-kiosk-switch-confirm]')).toHaveCount(0);
      await expect(page.locator('[data-band="B"] [data-kiosk-back]')).toHaveText('Back');
      await switchShot(page, size.name, '03-three-jobs-picker');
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

// Three breaks split band A into two columns here, and Switch work has the bottom row's left half.
for (const [width, height] of [[667, 375], [667, 325], [844, 390]] as const) {
  test.describe(`Time clock P3 polish sideways ${width}x${height} @kiosk-phone`, () => {
    useKioskContext({ width, height });

    test('Clock out and I stopped earlier take the whole first row above three breaks', async ({ page }) => {
      const errors = collectErrors(page);
      await openKiosk(page, { worker: 'switchThreeBreaksEarly' });
      await signIn(page);
      await screenIs(page, 'worker');
      await page.evaluate(() => document.fonts.ready);
      await expect(page.locator('[data-band="B"] [data-kiosk-action="switchWork"]')).toBeVisible();

      const band = await box(page, '[data-band="A"]');
      const pair = await box(page, '.k-out-pair');
      expect(Math.abs(pair.x - band.x), 'pair starts with band A').toBeLessThanOrEqual(1);
      expect(Math.abs(pair.width - band.width), 'pair is as wide as band A').toBeLessThanOrEqual(1);

      const buttons = await page.locator('main button:visible').evaluateAll((nodes) => nodes.map((el) => {
        const { x, y, width: w, height: h } = el.getBoundingClientRect();
        const text = document.createRange();
        text.selectNodeContents(el);
        const inner = text.getBoundingClientRect();
        const clipped = inner.x < x || inner.right > x + w || inner.y < y || inner.bottom > y + h;
        return { name: el.textContent ?? '', x, y, w, h, clipped };
      }));
      expect(buttons).toHaveLength(7);
      for (const [i, a] of buttons.entries()) {
        expect(a.clipped, `${a.name} is cut off`).toBe(false);
        expect(a.h, `${a.name} height`).toBeGreaterThanOrEqual(44);
        expect(a.y + a.h, `${a.name} is on screen`).toBeLessThanOrEqual(height);
        for (const b of buttons.slice(i + 1)) {
          const apart = a.x + a.w <= b.x || b.x + b.w <= a.x || a.y + a.h <= b.y || b.y + b.h <= a.y;
          expect(apart, `${a.name} and ${b.name} overlap`).toBe(true);
        }
      }
      expect(errors).toEqual([]);
    });
  });
}
