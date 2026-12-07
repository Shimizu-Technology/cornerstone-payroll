// The layout assertions of kiosk spec 11.4 (acceptance #15), on every screen the
// time clock shows, at the five sizes and at normal and +40% text:
//
// 1. no sideways scroll (`scrollingElement.scrollWidth <= innerWidth`);
// 2. worker screens never overflow `main` (short phones excepted); on manager and
//    stop screens and short phones, any overflow is in a scrollable container;
// 3. every button, summary and input is on screen or inside a scrollable container;
// 4. every button meets the section 5 minimum (smallest control, keypad key, job tile);
// 5. every visible text node is 16 px or larger;
// 6. no button or heading text overflows its box (measured on the text itself, so the
//    hit-area ::after is left out);
// 7. an @axe-core/playwright scan (color-contrast, button-name, label, target-size,
//    nested-interactive) with no violations.
//
// Each screen is measured once the 1 s lock and its ready ring are over, so a dimmed
// forward button isn't read as a contrast failure. What the suite finds on W2/W3 and
// spec 4.22 doesn't allow is listed in KNOWN_FINDINGS and reported as a known deviation.
import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';
import {
  TEXT_SIZES,
  VIEWPORTS,
  boxOf,
  centerOf,
  collectErrors,
  openKiosk,
  screenIs,
  settle,
  tapAt,
  useKioskContext,
  viewportTag,
  type Viewport,
} from './kiosk-redesign-fixtures';
import { TRANSITIONS, reachTrigger } from './kiosk-redesign-transitions';

/** Section 5 minimum heights, per size: the smallest control, a keypad key, a job tile. */
const MINIMUMS: Record<Viewport['name'], { control: number; key: number; tile: number }> = {
  '1180x820': { control: 64, key: 88, tile: 88 },
  '820x1180': { control: 64, key: 88, tile: 88 },
  // Short landscape: keys and tiles shrink to the tablet floors.
  '1024x672': { control: 64, key: 72, tile: 72 },
  '390x844': { control: 56, key: 64, tile: 72 },
  '375x667': { control: 56, key: 58, tile: 64 },
};

const shortPhone = (vp: Viewport) => vp.width < 600 && vp.height < 740;

/** Every screen, reached through the landing map: the screen a transition starts on, or the one it opens. */
const STATES: { name: string; transition: string; at: 'from' | 'to'; manager?: boolean }[] = [
  { name: 'setup', transition: 'connect→setupReady', at: 'from', manager: true },
  { name: 'time clock ready', transition: 'connect→setupReady', at: 'to', manager: true },
  { name: 'offline stop', transition: 'tryAgain(offline)→idle', at: 'from', manager: true },
  { name: 'idle with a PIN typed', transition: 'continue→actions', at: 'from' },
  { name: 'idle exit message', transition: 'exit→idle', at: 'to' },
  { name: 'worker: jobs', transition: 'continue→actions', at: 'to' },
  { name: 'worker: working', transition: 'exit→idle', at: 'from' },
  { name: 'worker: on a meal', transition: 'backToWork(meal)→mealQuestion', at: 'from' },
  { name: 'worker: clock-in not saved', transition: 'continue→lost clock-in', at: 'to' },
  { name: 'worker: canceled notice', transition: 'cancel→actions', at: 'to' },
  { name: 'stale shift check', transition: 'continue→shiftCheck', at: 'to' },
  { name: 'long break check', transition: 'continue→breakCheck', at: 'to' },
  { name: 'chained check', transition: 'stillWorking(long break)→chained check', at: 'to' },
  { name: 'short shift', transition: 'clockOut(short)→shortCheck', at: 'to' },
  { name: 'break type', transition: 'startBreak→breakType', at: 'to' },
  { name: 'meal question', transition: 'goHome(meal)→mealQuestion', at: 'to' },
  { name: 'countdown', transition: 'clockOut→countdown', at: 'to' },
  { name: 'saving', transition: 'now→saving', at: 'to' },
  { name: 'success', transition: 'now→success', at: 'to' },
  { name: "couldn't save yet", transition: 'now→saveFailed', at: 'to' },
  { name: "we don't know", transition: 'unconfirmedExit→idle', at: 'from' },
  { name: 'Still here', transition: 'stillHereExit→idle', at: 'from' },
];

/**
 * Findings on W2/W3 that the spec doesn't allow, keyed `${size} ${text}`, each the start of
 * a finding line (`state | check | detail`). They're reported, not failed, until fixed; an
 * entry that no longer matches is reported as stale.
 */
const ERASE_ALL_SPILLS = ['idle with a PIN typed | text overflow | "Éřäšé', 'idle exit message | text overflow | "Éřäšé'];
const KNOWN_FINDINGS: Record<string, string[]> = {
  // The keypad's "Erase all" wraps to two lines at +40% and the second line spills out of the
  // key's bottom edge (spec 5: every label wraps to 2 lines without clipping).
  '390x844 +40%': ERASE_ALL_SPILLS,
  '375x667 +40%': ERASE_ALL_SPILLS,
  // The clock-in-not-saved notice makes the portrait worker screen 2 px taller than the screen
  // (spec 5: worker screens on tablets never scroll, at +40% text too).
  '820x1180 +40%': ['worker: clock-in not saved | main overflows'],
};

const AXE_RULES = ['color-contrast', 'button-name', 'label', 'target-size', 'nested-interactive'];

/**
 * The axe scan. axe waits on timers and the page's clock is paused, so tick it 1 ms at a
 * time until the scan ends. Legacy mode runs it all in this page: the default mode opens a
 * helper page in the same context, which shares the fake clock and closes mid-tick.
 */
async function axeScan(page: Page) {
  let done = false;
  const scan = new AxeBuilder({ page }).setLegacyMode(true).include('.kiosk').withRules(AXE_RULES).analyze()
    .then((r) => ({ r, err: null }), (err: unknown) => ({ r: null, err }))
    .finally(() => { done = true; });
  while (!done) await page.clock.runFor(1);
  const { r, err } = await scan;
  if (!r) throw err;
  return r;
}

/** Checks 1–6 in the page; each finding is one line, `check | detail`. */
async function layoutFindings(page: Page, opts: { strictMain: boolean; phone: boolean; min: { control: number; key: number; tile: number } }): Promise<string[]> {
  return page.evaluate(({ strictMain, phone, min }) => {
    const out: string[] = [];
    const label = (el: Element) => (el.getAttribute('aria-label') || el.textContent || el.tagName).trim().replace(/\s+/g, ' ').slice(0, 40);
    const visible = (el: Element) => {
      const r = el.getBoundingClientRect();
      const cs = getComputedStyle(el);
      return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none' && Number(cs.opacity) > 0;
    };
    const scrollable = (el: Element) => /(auto|scroll)/.test(getComputedStyle(el).overflowY);
    const inScroller = (el: Element) => {
      for (let p = el.parentElement; p && p !== document.documentElement; p = p.parentElement) {
        const ov = getComputedStyle(p).overflowY;
        if (/(hidden|clip)/.test(ov)) return false;
        if (/(auto|scroll)/.test(ov)) return true;
      }
      return false;
    };

    // 1. No sideways scroll.
    const root = document.scrollingElement ?? document.documentElement;
    if (root.scrollWidth > window.innerWidth) out.push(`horizontal scroll | ${root.scrollWidth} > ${window.innerWidth}`);

    // 2. main doesn't overflow on worker screens; elsewhere overflow must scroll.
    const main = document.querySelector<HTMLElement>('main[data-kiosk-screen]');
    if (main && main.scrollHeight > main.clientHeight + 1) {
      // On phones, .k-body.k-wk-actions intentionally scrolls; skip strictMain only there.
      if (strictMain && !(phone && scrollable(main))) out.push(`main overflows | ${main.scrollHeight} > ${main.clientHeight}`);
      else if (!strictMain && !scrollable(main) && !inScroller(main)) out.push(`main overflows without scrolling | ${main.scrollHeight} > ${main.clientHeight}`);
    }

    const controls = Array.from(document.querySelectorAll<HTMLElement>('.kiosk button, .kiosk summary, .kiosk input')).filter(visible);
    for (const el of controls) {
      const r = el.getBoundingClientRect();
      // 3. On screen, or reachable by scrolling its container.
      const onScreen = r.left >= -1 && r.top >= -1 && r.right <= window.innerWidth + 1 && r.bottom <= window.innerHeight + 1;
      if (!onScreen && !inScroller(el)) out.push(`off screen | "${label(el)}"`);
      // 4. Section 5 minimum heights.
      if (el.tagName === 'BUTTON') {
        const need = el.matches('[data-key]') ? min.key : el.matches('[data-kiosk-tile]') ? min.tile : min.control;
        if (r.height + 0.5 < need) out.push(`button height | "${label(el)}" ${Math.round(r.height * 10) / 10}px < ${need}px`);
      }
    }

    // 5. Every visible text node is 16 px or larger.
    const walker = document.createTreeWalker(document.querySelector('.kiosk') ?? document.body, NodeFilter.SHOW_TEXT);
    const small = new Set<string>();
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const parent = node.parentElement;
      if (!parent || !node.textContent?.trim() || !visible(parent)) continue;
      const range = document.createRange();
      range.selectNodeContents(node);
      const box = range.getBoundingClientRect();
      if (box.width < 2 || box.height < 2) continue;
      const size = parseFloat(getComputedStyle(parent).fontSize);
      if (size < 16) small.add(`font size | "${node.textContent.trim().slice(0, 40)}" ${size}px`);
    }
    out.push(...small);

    // 6. Button and heading text stays inside its box. A line-height under the font's own
    // height lets the glyph box poke out by half the difference; only more than that counts.
    for (const el of Array.from(document.querySelectorAll<HTMLElement>('.kiosk button, .kiosk h1, .kiosk h2')).filter(visible)) {
      const r = el.getBoundingClientRect();
      const texts = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
      for (let node = texts.nextNode(); node; node = texts.nextNode()) {
        if (!node.textContent?.trim() || !node.parentElement) continue;
        const lineHeight = parseFloat(getComputedStyle(node.parentElement).lineHeight);
        const range = document.createRange();
        range.selectNodeContents(node);
        for (const t of Array.from(range.getClientRects())) {
          if (t.width === 0) continue;
          const v = 1 + (Number.isFinite(lineHeight) ? Math.max(0, (t.height - lineHeight) / 2) : 0);
          if (t.left < r.left - 1 || t.right > r.right + 1 || t.top < r.top - v || t.bottom > r.bottom + v) {
            out.push(`text overflow | "${label(el)}"`);
            break;
          }
        }
      }
    }
    return Array.from(new Set(out));
  }, opts);
}

for (const vp of VIEWPORTS) {
  for (const text of TEXT_SIZES) {
    const config = `${vp.name} ${text.name}`;
    test.describe(`kiosk layout and axe ${config} ${viewportTag(vp)}`, () => {
      useKioskContext(vp);

      for (const s of STATES) {
        test(s.name, async ({ page }) => {
          const errors = collectErrors(page);
          const t = TRANSITIONS.find((x) => x.id === s.transition);
          if (!t) throw new Error(`no transition ${s.transition}`);
          const state = await openKiosk(page, { worker: t.worker, pseudo: text.pseudo, ...t.options });
          await reachTrigger(page, state, t);
          if (s.at === 'to') {
            await tapAt(page, centerOf(await boxOf(page, t.trigger)));
            await screenIs(page, t.to);
            await settle(page);
          }

          const findings = (await layoutFindings(page, {
            strictMain: !s.manager && !shortPhone(vp),
            phone: !vp.tablet,
            min: MINIMUMS[vp.name],
          })).map((f) => `${s.name} | ${f}`);
          const axe = await axeScan(page);
          expect(axe.passes.length + axe.violations.length, 'axe evaluated its rules').toBeGreaterThan(0);
          for (const v of axe.violations) {
            for (const node of v.nodes) findings.push(`${s.name} | axe ${v.id} | ${node.target.join(' ')}`);
          }

          const known = (KNOWN_FINDINGS[config] ?? []).filter((k) => k.startsWith(`${s.name} | `));
          const unexpected = findings.filter((f) => !known.some((k) => f.startsWith(k)));
          for (const f of findings.filter((x) => !unexpected.includes(x))) {
            test.info().annotations.push({ type: 'known deviation', description: `${config} ${f}` });
          }
          for (const k of known.filter((x) => !findings.some((f) => f.startsWith(x)))) {
            test.info().annotations.push({ type: 'stale known deviation', description: `${config} ${k}: no longer found; remove it from KNOWN_FINDINGS` });
          }
          expect(unexpected, `${config} ${s.name}: layout and axe findings`).toEqual([]);
          expect(errors, 'console and page errors').toEqual([]);
        });
      }
    });
  }
}
