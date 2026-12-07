// Tap safety with real pointer events (kiosk spec 4.22, 11.4 #6, acceptance #8),
// touchscreen taps on the touch projects (kiosk-phone, kiosk-ipad-webkit) and mouse
// clicks on kiosk-tablet:
//
// - double and triple taps on the triggers marked `taps` in the landing map (every
//   answer-screen and countdown trigger, Back, Cancel and the "… now" taps) at 200,
//   500, 1000, 1200, 1500 and 2000 ms: only the first tap takes effect, no extra
//   punch is sent, and a deliberate tap works once the lock and guard clear;
// - Cancel at 100, 200, 500 and 900 ms into a count cancels, and nothing is saved;
// - a press that slides off a control shows the "slid off" cue and activates
//   nothing, while a release within the 12 px slop still counts;
// - a second finger or a resting palm neither drops nor doubles the tap.
//
// The fake clock is paused, so every gap is exact: the 1 s lock and the 2 s guard
// are tested at their edges, not near them.
import { expect, test, type Page } from '@playwright/test';
import {
  VIEWPORTS,
  advance,
  boxOf,
  centerOf,
  collectErrors,
  currentScreen,
  openKiosk,
  punches,
  screenIs,
  screenSnapshot,
  settle,
  signIn,
  step,
  useKioskContext,
  tapAt,
  viewportTag,
  type MockState,
} from './kiosk-redesign-fixtures';
import { TRANSITIONS, reachTrigger, type Transition } from './kiosk-redesign-transitions';

const GAPS = [200, 500, 1_000, 1_200, 1_500, 2_000];
const LANDING_GUARD_MS = 2_000;

/** What the first tap led to, to compare after each extra tap. */
async function snapshot(page: Page, state: MockState) {
  const view = await screenSnapshot(page);
  return { ...view, punches: punches(state).length };
}

/**
 * Whether a press at the point would land on an enabled control (its hit area included). A
 * finger reaches further than a mouse pointer: the browser snaps a touch to a control within
 * its touch area (touch adjustment), so on the touch projects a control within 24 px counts.
 */
async function controlUnder(page: Page, point: { x: number; y: number }): Promise<boolean> {
  const reach = test.info().project.use.hasTouch ? 24 : 0;
  return page.evaluate(({ x, y, reach }) => {
    const enabled = (el: Element | null | undefined) => {
      const control = el?.closest<HTMLButtonElement>('button, summary');
      return Boolean(control && control.closest('.kiosk') && !control.disabled);
    };
    if (enabled(document.elementFromPoint(x, y))) return true;
    return Array.from(document.querySelectorAll<HTMLButtonElement>('.kiosk button:not(:disabled), .kiosk summary')).some((el) => {
      const r = el.getBoundingClientRect();
      const dx = Math.max(r.left - x, 0, x - r.right);
      const dy = Math.max(r.top - y, 0, y - r.bottom);
      return r.width > 0 && Math.hypot(dx, dy) <= reach;
    });
  }, { ...point, reach });
}

/** A deliberate tap once the lock and guard have cleared: the destination works. */
async function proceed(page: Page, state: MockState, t: Transition, sentByFirst: number): Promise<void> {
  await settle(page);
  if (t.to === 'countdown') {
    // The count runs out and commits exactly once: the extra taps queued nothing.
    await advance(page, 5_200);
    await screenIs(page, 'success');
    expect(punches(state).length, `${t.id}: one punch after the count`).toBe(sentByFirst + 1);
    return;
  }
  if (t.to === 'idle') {
    await page.keyboard.type('24');
    await expect(page.locator('[data-dot="on"], [data-dot="reveal"]')).toHaveCount(2);
    return;
  }
  const before = await currentScreen(page);
  const target = page.locator('main [data-lock="fwd"]:not([data-kiosk-page]):not(:disabled)').first();
  await target.scrollIntoViewIfNeeded();
  const box = await target.boundingBox();
  if (!box) throw new Error(`${t.id}: no forward control on ${before}`);
  await tapAt(page, { x: box.x + box.width / 2, y: box.y + box.height / 2 });
  await expect.poll(() => currentScreen(page), { message: `${t.id}: a forward tap on ${before} works after the lock` }).not.toBe(before);
}

for (const vp of VIEWPORTS) {
  test.describe(`kiosk double and triple taps ${vp.name} ${viewportTag(vp)}`, () => {
    useKioskContext(vp);

    for (const t of TRANSITIONS.filter((x) => x.taps)) {
      test(`${t.id}`, async ({ page }) => {
        const errors = collectErrors(page);
        // The pointer type the time clock saw, to prove the touch projects tap with a finger.
        await page.addInitScript(() => {
          document.addEventListener('pointerdown', (e) => { document.documentElement.dataset.e2ePointer = e.pointerType; }, true);
        });
        const pointerType = test.info().project.use.hasTouch ? 'touch' : 'mouse';
        for (const gap of GAPS) {
          const state = await openKiosk(page, { worker: t.worker, ...t.options });
          await reachTrigger(page, state, t);
          const tapPoint = centerOf(await boxOf(page, t.trigger));
          const sentBefore = punches(state).length;
          await tapAt(page, tapPoint);
          await screenIs(page, t.to);
          expect(await page.evaluate(() => document.documentElement.dataset.e2ePointer), 'the pointer type').toBe(pointerType);
          const first = await snapshot(page, state);
          expect(first.punches - sentBefore, `${t.id}: punches the first tap sent`).toBe(t.sends ?? 0);
          // Past the guard, a second tap on a control under the spot is a new, deliberate tap.
          const strict = gap < LANDING_GUARD_MS || !(await controlUnder(page, tapPoint));
          // Each dropped tap restarts the 2 s guard, so at a 1000 ms gap tap 3 (2 s after the
          // first) is still inside the guard that tap 2 restarted.
          for (const n of [2, 3]) {
            await advance(page, gap);
            await tapAt(page, tapPoint);
            await advance(page, 50);
            const now = await snapshot(page, state);
            if (strict) {
              expect(now, `${vp.name} ${t.id}: tap ${n} at ${gap} ms changed nothing`).toEqual(first);
            } else {
              // A short phone's guard-covered overlap (4.22): the late tap may open the next
              // step, but never saves anything on its own.
              expect(now.punches, `${vp.name} ${t.id}: tap ${n} at ${gap} ms sent no punch`).toBe(first.punches);
            }
          }
          if (strict) await proceed(page, state, t, first.punches);
        }
        expect(errors, 'console and page errors').toEqual([]);
      });
    }

    test('Cancel at 100, 200, 500 and 900 ms into a count saves nothing', async ({ page }) => {
      const errors = collectErrors(page);
      const triggers = [
        { worker: 'working' as const, path: ['[data-kiosk-action="clockOut"]'] },
        { worker: 'working' as const, path: ['[data-kiosk-action="startBreak"]', '[data-kiosk-answer="unpaid_meal"]'] },
        { worker: 'meal' as const, path: ['[data-kiosk-action="endBreakOut"]', '[data-kiosk-answer="no-work"]'] },
      ];
      for (const { worker, path } of triggers) {
        for (const at of [100, 200, 500, 900]) {
          const state = await openKiosk(page, { worker });
          await signIn(page);
          for (const selector of path) await step(page, selector);
          await screenIs(page, 'countdown');
          await advance(page, at);
          // Cancel is never locked or guarded, even inside the first second.
          await page.locator('[data-kiosk-cancel]').click();
          await screenIs(page, 'worker');
          await expect(page.locator('[data-kiosk-notice]')).toContainText('Canceled. Nothing was saved.');
          await advance(page, 6_000);
          expect(punches(state), `${path.join(' → ')}: Cancel at ${at} ms`).toEqual([]);
          await expect.poll(
            () => state.calls.some((c) => /\/actions\/[^/]+\/cancel$/.test(c.path)),
            { message: 'the intent is closed as canceled', timeout: 3_000 },
          ).toBe(true);
        }
      }
      expect(errors).toEqual([]);
    });

    test('a press that slides off activates nothing and shows the cue; inside the 12 px slop it counts', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page, { worker: 'working' });
      await signIn(page);
      await step(page, '[data-kiosk-action="startBreak"]', 'breakType');
      await settle(page);
      const tile = page.locator('[data-kiosk-answer="unpaid_meal"]');
      for (const off of [13, 40]) {
        const box = await boxOf(page, '[data-kiosk-answer="unpaid_meal"]');
        const c = centerOf(box);
        await page.mouse.move(c.x, c.y);
        await page.mouse.down();
        await expect(tile).toHaveClass(/k-pressed/);
        // Straight down, so the release stays inside even the narrowest viewport.
        await page.mouse.move(c.x, box.y + box.height + off, { steps: 4 });
        await page.mouse.up();
        await expect(tile, `slid ${off} px past the edge`).toHaveClass(/k-slid/);
        await expect(tile).not.toHaveClass(/k-pressed/);
        await advance(page, 300);
        await expect(tile).not.toHaveClass(/k-slid/);
        expect(await currentScreen(page), `slid ${off} px: no activation`).toBe('breakType');
        await settle(page);
      }
      // Slid 10 px past the edge: still inside the box plus 12 px, so it counts on release.
      const box = await boxOf(page, '[data-kiosk-answer="unpaid_meal"]');
      const c = centerOf(box);
      await page.mouse.move(c.x, c.y);
      await page.mouse.down();
      await page.mouse.move(c.x, box.y + box.height + 10, { steps: 4 });
      await page.mouse.up();
      await screenIs(page, 'countdown');
      await advance(page, 5_200);
      await screenIs(page, 'success');
      expect(punches(state).map((p) => p.path)).toEqual(['/breaks/start']);
      expect(errors).toEqual([]);
    });

    test('a second finger or a resting palm neither drops nor doubles the tap', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page, { worker: 'working' });
      await signIn(page);
      await step(page, '[data-kiosk-action="startBreak"]', 'breakType');
      await settle(page);
      const meal = centerOf(await boxOf(page, '[data-kiosk-answer="unpaid_meal"]'));
      const rest = centerOf(await boxOf(page, '[data-kiosk-answer="paid_rest"]'));
      // Pointer events as a touchscreen sends them: the first finger down is the primary one.
      await page.evaluate(({ meal, rest }) => {
        const fire = (type: string, id: number, primary: boolean, p: { x: number; y: number }) => {
          const target = document.elementFromPoint(p.x, p.y) ?? document.body;
          target.dispatchEvent(new PointerEvent(type, { bubbles: true, cancelable: true, composed: true, pointerId: id, pointerType: 'touch', isPrimary: primary, clientX: p.x, clientY: p.y, button: 0, buttons: type === 'pointerup' ? 0 : 1 }));
        };
        // A primary finger presses the meal tile; a second finger (not primary) taps the rest tile meanwhile.
        fire('pointerdown', 1, true, meal);
        fire('pointerdown', 2, false, rest);
        fire('pointerup', 2, false, rest);
        fire('pointerup', 1, true, meal);
      }, { meal, rest });
      await screenIs(page, 'countdown');
      await expect(page.locator('main[data-kiosk-screen="countdown"]')).toHaveAttribute('data-kind', /break/);
      await advance(page, 5_200);
      await screenIs(page, 'success');
      const sent = punches(state);
      expect(sent.map((p) => p.path), 'one punch, for the primary finger').toEqual(['/breaks/start']);
      expect(sent[0].body?.break_type, 'the meal tile the primary finger tapped').toBe('unpaid_meal');
      expect(errors).toEqual([]);
    });
  });
}
