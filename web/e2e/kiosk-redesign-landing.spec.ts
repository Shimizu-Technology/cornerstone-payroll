// The landing map (kiosk spec 4.22, 11.4 #6, acceptance #8): for every
// screen-changing tap, at five sizes and on phones turned sideways (667×375,
// 844×390), at normal and +40% text, measure the
// trigger's box, tap its centre, and list every enabled control on the new screen
// that overlaps the box.
//
// - Tablets (all three sizes, both text sizes) and 390×844 at normal text: no
//   overlap except the controls the map allows there.
// - Short phones (375×667, and 390×844 at +40%), phones turned sideways, and the
//   manager and offline steps:
//   every overlap must be covered by the landing guard. The spec proves it by
//   pressing the overlapping control at the point nearest the tap and checking the
//   press is dropped (no screen change, no punch), inside the 1 s forward lock and
//   again at 1.2 s and 1.6 s, after it, where only the 2 s guard can drop it. It
//   lists the transitions where such overlaps are expected, so a new one fails.
import { expect, test, type Page } from '@playwright/test';
import {
  TEXT_SIZES,
  LANDING_VIEWPORTS,
  advance,
  boxOf,
  centerOf,
  collectErrors,
  openKiosk,
  punches,
  screenIs,
  screenSnapshot,
  tapAt,
  useKioskContext,
  viewportTag,
  type Box,
  type TextSize,
  type LandingViewport,
} from './kiosk-redesign-fixtures';
import { TRANSITIONS, reachTrigger } from './kiosk-redesign-transitions';

const GUARD_PX = 48;
/**
 * When the retaps land, in ms after the trigger: inside the 1 s forward lock, then at
 * 1.2 s and 1.6 s, past it, where a forward control would take the press unless the
 * 2 s landing guard drops it. Each round spaces its retaps a few ms apart.
 */
const RETAP_ROUNDS_MS = [200, 1_200, 1_600];
const RETAP_ROUND_SPAN_MS = 250;

/**
 * Where the map can't separate everything and the landing guard covers it (4.22; revision-5
 * changelog): the short phone, the taller one at +40%, and phones turned sideways, where about
 * 300 px under the header holds every screen's actions in the same right-hand column.
 */
function guardCovered(vp: LandingViewport, text: TextSize): boolean {
  return vp.name === '375x667' || (vp.name === '390x844' && text.pseudo) || vp.name === '667x375' || vp.name === '844x390';
}

/**
 * The transitions whose destination may overlap the trigger on a guard-covered size.
 * Anything else that overlaps there is a regression.
 */
const EXPECTED_GUARD_COVERED: Record<string, string[]> = {
  '375x667 normal': [
    'backToWork(meal)→mealQuestion', 'backToWork(422 over 30)→mealQuestion', 'goHome(meal)→mealQuestion', 'clockOut(short)→shortCheck',
    'stillWorking→actions', 'forgotBreak→actions', 'goBack(short)→actions', 'continue→lost clock-in',
    'stillOnBreak→actions', 'stillWorking(long break)→chained check', 'chained stillOnBreak→actions',
    'chained forgotBreak→actions', 'stillHereYes→worker',
  ],
  '375x667 +40%': [
    'backToWork(meal)→mealQuestion', 'backToWork(422 over 30)→mealQuestion', 'goHome(meal)→mealQuestion', 'clockOut(short)→shortCheck',
    'stillWorking→actions', 'stillOnBreak→actions', 'forgotBreak→actions', 'goBack(short)→actions', 'continue→lost clock-in',
    'continue→actions', 'newShift→actions',
    'stillWorking(long break)→chained check', 'chained stillOnBreak→actions', 'chained forgotBreak→actions',
    'tryNow(saveFailed)→success', 'leaving→success', 'stillHereYes→worker',
  ],
  // p3.04 (#877) extended idle.forgot ("Ask your manager for a new one."); at +40% text this
  // wraps to two lines on 390 px, causing the flex-end keypad column to shift Continue up into
  // the pagination zone on the actions screen. The landing guard covers the overlap.
  '390x844 +40%': [
    'backToWork(meal)→mealQuestion', 'clockOut(short)→shortCheck',
    'stillWorking→actions', 'stillOnBreak→actions', 'forgotBreak→actions', 'goBack(short)→actions',
    'continue→lost clock-in', 'continue→actions',
    'stillWorking(long break)→chained check', 'chained stillOnBreak→actions', 'chained forgotBreak→actions',
    'stillHereYes→worker',
  ],
  // Phones turned sideways: Continue, the answers and Undo all sit in the one right-hand column, so
  // the next screen's actions land near the tap and the guard drops them (proved below).
  '667x375 normal': [
    'back(mealQuestion)→actions', 'continue→breakCheck', 'continue→shiftCheck', 'goBack(short)→actions',
    'goHome(meal)→mealQuestion', 'stillHereYes→worker', 'stillOnBreak→actions',
    'stillWorking(long break)→chained check', 'stillWorking→actions', 'undo(break start)→actions',
    'undo(meal go home)→actions', 'undo→actions',
  ],
  '667x375 +40%': [
    'back(mealQuestion)→actions', 'cancel(switch)→actions', 'continue→actions', 'continue→breakCheck', 'continue→lost clock-in',
    'continue→shiftCheck', 'goBack(short)→actions', 'goHome(meal)→mealQuestion', 'stillHereYes→worker',
    'stillOnBreak→actions', 'stillWorking(long break)→chained check', 'stillWorking→actions',
    'undo(break start)→actions', 'undo(meal go home)→actions', 'undo→actions',
  ],
  '844x390 normal': [
    'back(mealQuestion)→actions', 'continue→breakCheck', 'continue→shiftCheck', 'stillHereYes→worker',
    'stillWorking→actions', 'undo(break start)→actions', 'undo(meal go home)→actions', 'undo→actions',
  ],
  '844x390 +40%': [
    'back(mealQuestion)→actions', 'continue→actions', 'continue→breakCheck', 'continue→lost clock-in',
    'continue→shiftCheck', 'goBack(short)→actions', 'goHome(meal)→mealQuestion', 'stillHereYes→worker',
    'stillOnBreak→actions', 'stillWorking(long break)→chained check', 'stillWorking→actions',
    'undo(break start)→actions', 'undo(meal go home)→actions', 'undo→actions',
  ],
};

/**
 * Overlaps on a size the map says is fully separated (spec 4.22), measured by this
 * suite and reported for a W2/W3 follow-up. They're held to the guard-covered rule
 * (every overlap near the tap is dropped) until fixed, so a new one still fails.
 */
const KNOWN_DEVIATIONS: Record<string, string[]> = {
  // Still here's Yes reaches into Start break's hit area (its box plus 4 px); the tap centre is 34 px clear.
  '390x844 normal': ['stillHereYes→worker'],
};

interface Control extends Box { text: string; key: string }

function intersect(a: Box, b: Box): Box | null {
  const x = Math.max(a.x, b.x);
  const y = Math.max(a.y, b.y);
  const right = Math.min(a.x + a.width, b.x + b.width);
  const bottom = Math.min(a.y + a.height, b.y + b.height);
  return right > x && bottom > y ? { x, y, width: right - x, height: bottom - y } : null;
}

/** The point of `box` nearest `p`, nudged up to 1 px inside (less in a sliver) so the press lands on the control. */
function nearestInside(box: Box, p: { x: number; y: number }) {
  const clamp = (v: number, lo: number, hi: number) => {
    const pad = Math.min(1, (hi - lo) / 2);
    return Math.min(Math.max(v, lo + pad), hi - pad);
  };
  return { x: clamp(p.x, box.x, box.x + box.width), y: clamp(p.y, box.y, box.y + box.height) };
}

/**
 * Every enabled button and summary on the time clock, with a key that survives
 * re-rendering. The box is the hit area, not just the visible box: buttons and tiles
 * extend 4 px past their corners and keys over half the gap, with an absolutely
 * placed ::after (tokens.css), and a press there activates the control.
 */
async function enabledControls(page: Page): Promise<Control[]> {
  return page.$$eval('.kiosk button:not(:disabled), .kiosk summary', (els) => els.map((el, i) => {
    const r = el.getBoundingClientRect();
    const after = getComputedStyle(el, '::after');
    const out = (v: string) => (after.content !== 'none' && after.position === 'absolute' && v.endsWith('px') ? Math.max(0, -parseFloat(v)) : 0);
    const [top, right, bottom, left] = [out(after.top), out(after.right), out(after.bottom), out(after.left)];
    return {
      x: r.x - left, y: r.y - top, width: r.width + left + right, height: r.height + top + bottom,
      text: (el.textContent ?? '').trim().slice(0, 48), key: `${i}:${el.outerHTML.slice(0, 160)}`,
    };
  }).filter((c) => c.width > 0 && c.height > 0));
}

async function allowedKeys(page: Page, selectors: string[]): Promise<Set<string>> {
  if (selectors.length === 0) return new Set();
  const all = await page.$$eval('.kiosk button:not(:disabled), .kiosk summary', (els, sel) => els
    .map((el, i) => (el.matches(sel) ? `${i}:${el.outerHTML.slice(0, 160)}` : null))
    .filter((k): k is string => k !== null), selectors.join(','));
  return new Set(all);
}

for (const vp of LANDING_VIEWPORTS) {
  for (const text of TEXT_SIZES) {
    const config = `${vp.name} ${text.name}`;
    test.describe(`kiosk landing map ${config} ${viewportTag(vp)}`, () => {
      useKioskContext(vp);

      for (const t of TRANSITIONS) {
        test(`${t.id}`, async ({ page }) => {
          const errors = collectErrors(page);
          const state = await openKiosk(page, { worker: t.worker, pseudo: text.pseudo, ...t.options });
          await reachTrigger(page, state, t);

          const trigger = await boxOf(page, t.trigger);
          const tapPoint = centerOf(trigger);
          const sentBefore = punches(state).length;
          await tapAt(page, tapPoint);
          await screenIs(page, t.to);
          if (t.ready) await page.locator(t.ready).waitFor();
          // The fake clock is paused, so the destination is measured inside its lock and guard.
          const controls = await enabledControls(page);
          const allowed = await allowedKeys(page, t.allowed ?? []);
          const overlaps = controls.filter((c) => !allowed.has(c.key) && intersect(c, trigger) !== null);
          // Saving shows as the tap lands, before the punch reaches the mock (which records it once
          // it has read the headers), so wait for the count rather than reading it once.
          await expect.poll(() => punches(state).length - sentBefore, { message: 'punches the trigger sent' }).toBe(t.sends ?? 0);

          const known = (KNOWN_DEVIATIONS[config] ?? []).includes(t.id);
          if (known) {
            test.info().annotations.push(overlaps.length > 0
              ? { type: 'known deviation', description: `${config} ${t.id}: ${JSON.stringify(overlaps.map((c) => c.text))} overlaps the tap's box` }
              // Fixed: the entry can come out of KNOWN_DEVIATIONS, and the case is then held to the strict rule.
              : { type: 'stale known deviation', description: `${config} ${t.id}: no longer overlaps; remove it from KNOWN_DEVIATIONS` });
          }
          const covered = t.managerStep || known || guardCovered(vp, text);
          if (!covered) {
            expect(overlaps.map((c) => c.text), `${config}: controls under ${t.id}`).toEqual([]);
          } else if (overlaps.length > 0) {
            if (!t.managerStep && !known) {
              expect(EXPECTED_GUARD_COVERED[config] ?? [], `${config}: ${t.id} overlaps ${JSON.stringify(overlaps.map((c) => c.text))}, not a documented guard-covered case`).toContain(t.id);
            }
            // A "did it take?" retap lands on the tap's spot, give or take a fingertip: the guard
            // must drop a press on the tap itself and on every overlap within its 48 px, both in
            // the forward lock and after it. Overlaps only further out (a wide trigger's far
            // edge) aren't under the finger; they're noted.
            const before = await screenSnapshot(page);
            const sent = punches(state).length;
            const retaps = [{ label: 'the tap spot', point: tapPoint }];
            for (const c of overlaps) {
              const point = nearestInside(intersect(c, trigger) as Box, tapPoint);
              const distance = Math.hypot(point.x - tapPoint.x, point.y - tapPoint.y);
              if (distance < GUARD_PX) {
                retaps.push({ label: `"${c.text}"`, point });
              } else {
                test.info().annotations.push({ type: 'outside guard radius', description: `${config} ${t.id}: "${c.text}" ${Math.round(distance)} px from the tap` });
              }
            }
            const gap = Math.min(50, Math.floor(RETAP_ROUND_SPAN_MS / retaps.length));
            let elapsed = 0;
            for (const round of RETAP_ROUNDS_MS) {
              await advance(page, round - elapsed);
              elapsed = round;
              for (const { label, point } of retaps) {
                await tapAt(page, point);
                await advance(page, gap);
                elapsed += gap;
                const when = `${round < 1_000 ? 'in the lock' : 'after the lock'}, ${elapsed} ms after the tap`;
                expect(await screenSnapshot(page), `${config}: ${t.id} retap on ${label} dropped ${when}`).toEqual(before);
                expect(punches(state).length, `${config}: ${t.id} retap on ${label} sent nothing ${when}`).toBe(sent);
              }
            }
          }
          expect(errors, 'console and page errors').toEqual([]);
        });
      }
    });
  }
}
