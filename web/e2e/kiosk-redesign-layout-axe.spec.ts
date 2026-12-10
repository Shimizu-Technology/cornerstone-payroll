// The layout assertions of kiosk spec 11.4 (acceptance #15), on every screen the
// time clock shows, at every size it must fit (phones upright and sideways, tablets
// both ways) and at normal and +40% text:
//
// 1. no page scroll either way (`scrollingElement` no bigger than the window);
// 2. main never overflows. The one exception is +40% text on the smallest phone
//    (375×667 upright or sideways), where the overflow must scroll inside main;
// 3. every button, summary and input is wholly on screen and not cut off by a box
//    around it (same exception); on idle that includes all 12 keys and Continue, and
//    every screen's primary action is checked by name;
// 4. no text or control is cut off by a box around it (the clock under the header);
// 5. every button meets the minimum height for its size (smallest control, keypad key, job tile);
// 6. every visible text node is 16 px or larger;
// 7. no button or heading text overflows its box (measured on the text itself, so the
//    hit-area ::after is left out);
// 8. an @axe-core/playwright scan (color-contrast, button-name, label, target-size,
//    nested-interactive) with no violations.
//
// Each screen is measured once the 1 s lock and its ready ring are over, so a dimmed
// forward button isn't read as a contrast failure. A finding the spec doesn't allow yet
// goes in KNOWN_FINDINGS and is reported as a known deviation.
import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';
import {
  FIT_VIEWPORTS,
  TEXT_SIZES,
  boxOf,
  centerOf,
  collectErrors,
  openKiosk,
  screenIs,
  settle,
  tapAt,
  useKioskContext,
  viewportTag,
  type FitViewport,
  type TextSize,
} from './kiosk-redesign-fixtures';
import { TRANSITIONS, reachTrigger } from './kiosk-redesign-transitions';

/**
 * Minimum heights per size: the smallest control, a keypad key, a job tile. Section 5's sizes
 * where they fit; a phone turned sideways has about 300 px under the header, so there every
 * control keeps the 44 px tap target.
 */
const SIDEWAYS = { control: 44, key: 44, tile: 44 };
const MINIMUMS: Record<FitViewport['name'], { control: number; key: number; tile: number }> = {
  '1180x820': { control: 64, key: 88, tile: 88 },
  '1366x1024': { control: 64, key: 88, tile: 88 },
  '1024x768': { control: 64, key: 88, tile: 88 },
  '820x1180': { control: 64, key: 88, tile: 88 },
  // Shorter portrait tablets: keys and tiles close up toward the tablet floor.
  '768x1024': { control: 64, key: 72, tile: 72 },
  // Short landscape: keys and tiles shrink to the tablet floors.
  '1024x672': { control: 64, key: 72, tile: 72 },
  '430x932': { control: 56, key: 64, tile: 72 },
  '390x844': { control: 56, key: 64, tile: 72 },
  '375x667': { control: 56, key: 58, tile: 64 },
  '932x430': SIDEWAYS,
  '844x390': SIDEWAYS,
  '667x375': SIDEWAYS,
};

/** The one case allowed to scroll inside main: +40% text on the smallest phone, either way up. */
const mayScroll = (vp: FitViewport, text: TextSize) => text.pseudo && (vp.name === '375x667' || vp.name === '667x375');

/**
 * Every screen, reached through the landing map: the screen a transition starts on, or the one it
 * opens, and the control that screen exists for, which must be wholly on screen.
 */
const IDLE_KEYS = '[data-kiosk-keypad] [data-key], [data-kiosk-continue]';
const STATES: { name: string; transition: string; at: 'from' | 'to'; primary: string }[] = [
  { name: 'setup', transition: 'connect→setupReady', at: 'from', primary: '.k-connect' },
  { name: 'time clock ready', transition: 'connect→setupReady', at: 'to', primary: '.k-ready-start' },
  { name: 'offline stop', transition: 'tryAgain(offline)→idle', at: 'from', primary: '.k-stop .k-btn-ink' },
  { name: 'idle with a PIN typed', transition: 'continue→actions', at: 'from', primary: IDLE_KEYS },
  { name: 'idle exit message', transition: 'exit→idle', at: 'to', primary: IDLE_KEYS },
  { name: 'worker: jobs', transition: 'continue→actions', at: 'to', primary: '[data-kiosk-tile]' },
  { name: 'worker: working', transition: 'exit→idle', at: 'from', primary: '[data-kiosk-action="clockOut"]' },
  { name: 'worker: on a meal', transition: 'backToWork(meal)→mealQuestion', at: 'from', primary: '[data-kiosk-action="endBreak"]' },
  { name: 'worker: clock-in not saved', transition: 'continue→lost clock-in', at: 'to', primary: '[data-kiosk-action="leaving"]' },
  { name: 'worker: undone notice', transition: 'undo→actions', at: 'to', primary: '[data-kiosk-action="clockOut"]' },
  { name: 'stale shift check', transition: 'continue→shiftCheck', at: 'to', primary: '[data-kiosk-answer]' },
  { name: 'long break check', transition: 'continue→breakCheck', at: 'to', primary: '[data-kiosk-answer]' },
  { name: 'chained check', transition: 'stillWorking(long break)→chained check', at: 'to', primary: '[data-kiosk-answer]' },
  { name: 'short shift', transition: 'clockOut(short)→shortCheck', at: 'to', primary: '[data-kiosk-answer]' },
  { name: 'meal question', transition: 'goHome(meal)→mealQuestion', at: 'to', primary: '[data-kiosk-answer]' },
  { name: 'saving', transition: 'clockOut→saving', at: 'to', primary: 'main h1' },
  { name: 'success', transition: 'clockOut→success', at: 'to', primary: '[data-kiosk-done], [data-kiosk-undo]' },
  { name: "couldn't save yet", transition: 'clockOut→saveFailed', at: 'to', primary: '[data-kiosk-action="retry"], [data-kiosk-exit]' },
  { name: "we don't know", transition: 'unconfirmedExit→idle', at: 'from', primary: '[data-kiosk-exit]' },
  { name: 'Still here', transition: 'stillHereExit→idle', at: 'from', primary: '[data-kiosk-still-here] button' },
];

/**
 * Findings the spec doesn't allow yet, keyed `${size} ${text}`, each the start of a finding line
 * (`state | check | detail`). They're reported, not failed, until fixed; an entry that no longer
 * matches is reported as stale.
 */
const KNOWN_FINDINGS: Record<string, string[]> = {};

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

/** Checks 1–7 in the page; each finding is one line, `check | detail`. */
async function layoutFindings(page: Page, opts: { mayScroll: boolean; primary: string; min: { control: number; key: number; tile: number } }): Promise<string[]> {
  return page.evaluate(({ mayScroll, primary, min }) => {
    const out: string[] = [];
    const label = (el: Element) => (el.getAttribute('aria-label') || el.textContent || el.tagName).trim().replace(/\s+/g, ' ').slice(0, 40);
    const visible = (el: Element) => {
      const r = el.getBoundingClientRect();
      const cs = getComputedStyle(el);
      return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none' && Number(cs.opacity) > 0;
    };
    // Text inside a closed <details> isn't shown, whatever its box says.
    const shown = (el: Element) => visible(el) && !el.closest('.k-sr') && !el.closest('details:not([open]) > :not(summary)');
    const onScreen = (r: DOMRect) => r.left >= -1 && r.top >= -1 && r.right <= window.innerWidth + 1 && r.bottom <= window.innerHeight + 1;
    /** How the nearest box that cuts off overflow treats `el`: null when it's wholly inside. */
    const cutBy = (el: Element): 'scroll' | 'clip' | null => {
      const r = el.getBoundingClientRect();
      for (let p = el.parentElement; p && p !== document.body; p = p.parentElement) {
        const cs = getComputedStyle(p);
        if (cs.overflowX === 'visible' && cs.overflowY === 'visible') continue;
        const pr = p.getBoundingClientRect();
        if (r.top >= pr.top - 1 && r.bottom <= pr.bottom + 1 && r.left >= pr.left - 1 && r.right <= pr.right + 1) return null;
        return /(auto|scroll)/.test(cs.overflowY) ? 'scroll' : 'clip';
      }
      return null;
    };

    // 1. No page scroll, either way.
    const root = document.scrollingElement ?? document.documentElement;
    if (root.scrollWidth > window.innerWidth) out.push(`horizontal scroll | ${root.scrollWidth} > ${window.innerWidth}`);
    if (root.scrollHeight > window.innerHeight) out.push(`page scroll | ${root.scrollHeight} > ${window.innerHeight}`);

    // 2. main never overflows; with +40% text on the smallest phone it may, inside a scroll.
    const main = document.querySelector<HTMLElement>('main[data-kiosk-screen]');
    if (main && main.scrollHeight > main.clientHeight + 1) {
      const scrolls = /(auto|scroll)/.test(getComputedStyle(main).overflowY);
      if (!mayScroll) out.push(`main overflows | ${main.scrollHeight} > ${main.clientHeight}`);
      else if (!scrolls) out.push(`main overflows without scrolling | ${main.scrollHeight} > ${main.clientHeight}`);
    }

    // 3. Every control wholly on screen and not cut off (or, where allowed, reachable by scrolling),
    // with the screen's primary action (on idle, all 12 keys and Continue) checked by name.
    const controls = Array.from(document.querySelectorAll<HTMLElement>('.kiosk button, .kiosk summary, .kiosk input')).filter(visible);
    for (const el of controls) {
      const r = el.getBoundingClientRect();
      const cut = cutBy(el);
      if (!(onScreen(r) && cut === null) && !(mayScroll && cut === 'scroll')) out.push(`off screen | "${label(el)}"`);
      // 5. Minimum heights.
      if (el.tagName === 'BUTTON') {
        const need = el.matches('[data-key]') ? min.key : el.matches('[data-kiosk-tile]') ? min.tile : min.control;
        if (r.height + 0.5 < need) out.push(`button height | "${label(el)}" ${Math.round(r.height * 10) / 10}px < ${need}px`);
      }
    }
    const primaries = Array.from(document.querySelectorAll<HTMLElement>(primary)).filter(visible);
    if (primaries.length === 0) out.push(`primary action missing | ${primary}`);
    if (primary.includes('data-key') && primaries.length !== 13) out.push(`keypad incomplete | ${primaries.length} of 12 keys and Continue`);
    for (const el of primaries) {
      if (!onScreen(el.getBoundingClientRect()) || cutBy(el) !== null) {
        if (!(mayScroll && cutBy(el) === 'scroll')) out.push(`primary action not in view | "${label(el)}"`);
      }
    }

    // 4. Nothing is cut off by a box around it: the clock under the header, a notice under a column's edge.
    const parts = '.kiosk h1, .kiosk h2, .kiosk p, .kiosk .k-clock, .kiosk .k-date, .kiosk .k-dots, .kiosk .k-status, .kiosk .k-metric, .kiosk .k-panel, .kiosk .k-cd-ring, .kiosk .k-ok-ring';
    for (const el of Array.from(document.querySelectorAll<HTMLElement>(parts)).filter(shown)) {
      const cut = cutBy(el);
      if (cut === 'clip' || (cut === 'scroll' && !mayScroll)) out.push(`cut off | "${label(el)}"`);
    }

    // 6. Every visible text node is 16 px or larger.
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

    // 7. Button and heading text stays inside its box. A line-height under the font's own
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

for (const vp of FIT_VIEWPORTS) {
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
            mayScroll: mayScroll(vp, text),
            primary: s.primary,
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
