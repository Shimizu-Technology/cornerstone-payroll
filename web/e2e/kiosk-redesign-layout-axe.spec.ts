// The layout assertions of kiosk spec 11.4 (acceptance #15), on every screen the
// time clock shows, at every size it must fit (phones upright and sideways, tablets
// both ways) at normal and +40% text, and at what Safari really shows with its
// toolbars up (375×555, 390×664, 768×920, 667×325, 812×325, 844×340, and 900×540) at
// normal text:
//
// 1. no page scroll either way (`scrollingElement` no bigger than the window);
// 2. main never overflows. The one exception is +40% text on the smallest phone
//    (375×667 upright or sideways), where the overflow must scroll inside main;
// 3. every button, summary and input is wholly on screen and not cut off by a box
//    around it (same exception); on idle that includes all 12 keys and Continue, and
//    every screen's primary action is checked by name;
// 4. no text or control is cut off by a box around it (the clock under the header);
// 5. every button meets the minimum height for its size (smallest control, keypad key, job tile),
//    and on compact landscape screens (<= 600 px tall, including sideways phones and 900×540)
//    no break button is taller than Clock out above it;
// 6. every visible text node is 16 px or larger;
// 7. no button or heading text overflows its box (measured on the text itself, so the
//    hit-area ::after is left out);
// 8. opening a <details> row (For managers, the "before you leave it" rows) never moves its
//    summary: it opens below or in place (UI-07);
// 9. an @axe-core/playwright scan (color-contrast, button-name, label, target-size,
//    nested-interactive) with no violations.
//
// Each screen is measured once the 1 s lock and its ready ring are over, so a dimmed
// forward button isn't read as a contrast failure. A finding the spec doesn't allow yet
// goes in KNOWN_FINDINGS and is reported as a known deviation.
import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';
import {
  FIT_VIEWPORTS,
  SAFARI_VIEWPORTS,
  TEXT_SIZES,
  advance,
  boxOf,
  centerOf,
  collectErrors,
  openKiosk,
  screenIs,
  settle,
  signIn,
  step,
  tap,
  tapAt,
  useKioskContext,
  viewportTag,
  type FitViewport,
  type KioskOptions,
  type MockState,
  type SafariViewport,
  type TextSize,
  type WorkerName,
} from './kiosk-redesign-fixtures';
import { TRANSITIONS, reachTrigger } from './kiosk-redesign-transitions';

/**
 * Minimum heights per size: the smallest control, a keypad key, a job tile. Section 5's sizes
 * where they fit; a phone turned sideways has about 300 px under the header, so there every
 * control keeps the 44 px tap target.
 */
const SIDEWAYS = { control: 44, key: 44, tile: 44 };
const MINIMUMS: Record<FitViewport['name'] | SafariViewport['name'], { control: number; key: number; tile: number }> = {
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
  // Safari with its toolbars: everything scales down with the height, never under 44 px.
  '390x664': { control: 55, key: 57, tile: 63 },
  '375x555': { control: 44, key: 44, tile: 48 },
  '768x920': { control: 52, key: 66, tile: 66 },
  // A landscape window 600 px tall or less takes the sideways phone layout.
  '900x540': SIDEWAYS,
  '667x325': SIDEWAYS,
  '812x325': SIDEWAYS,
  '844x340': SIDEWAYS,
  '932x430': SIDEWAYS,
  '844x390': SIDEWAYS,
  '667x375': SIDEWAYS,
};

/** The one case allowed to scroll inside main: +40% text on the smallest phone, either way up. */
const mayScroll = (vp: { name: string }, text: TextSize) => text.pseudo && (vp.name === '375x667' || vp.name === '667x375');

/**
 * Every screen, reached through the landing map (the screen a transition starts on, or the one it
 * opens) or by its own steps, and the control that screen exists for, which must be wholly on screen.
 */
const IDLE_KEYS = '[data-kiosk-keypad] [data-key], [data-kiosk-continue]';
type State = { name: string; primary: string } & (
  | { transition: string; at: 'from' | 'to' }
  | { worker: WorkerName; options?: Omit<KioskOptions, 'worker' | 'pseudo'>; reach: (page: Page, state: MockState) => Promise<void> }
);
const STILL_HERE = '[data-kiosk-still-here] button';
const stillHereOn = async (page: Page) => {
  await advance(page, 46_000);
  await page.locator('[data-kiosk-still-here]').waitFor();
};
const STATES: State[] = [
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
  { name: 'Still here', transition: 'stillHereExit→idle', at: 'from', primary: STILL_HERE },
  // Still here's longer words: over the meal question, and over "couldn't save yet".
  {
    name: 'Still here (meal)', worker: 'meal', primary: STILL_HERE,
    reach: async (page) => { await signIn(page); await step(page, '[data-kiosk-action="endBreakOut"]', 'mealQuestion'); await stillHereOn(page); },
  },
  {
    name: 'Still here (failed)', worker: 'working', options: { netDown: true }, primary: STILL_HERE,
    reach: async (page) => { await signIn(page); await step(page, '[data-kiosk-action="clockOut"]', 'saveFailed'); await stillHereOn(page); },
  },
  // The manager's renewal banner within 2 days of the pairing ending (4.2, [J]).
  {
    name: 'idle with the urgent renewal banner', worker: 'out', options: { expiresAt: '2026-12-08T08:00:00+10:00' }, primary: IDLE_KEYS,
    reach: async (page) => { await screenIs(page, 'idle'); await settle(page); await page.locator('[data-kiosk-renew="urgent"]').waitFor(); },
  },
  {
    name: 'Switch time clock', worker: 'out', primary: '[data-kiosk-switch-dialog] button',
    reach: async (page) => {
      await screenIs(page, 'idle');
      await settle(page);
      await tap(page, '[data-kiosk-device-switch]');
      await page.locator('[data-kiosk-switch-dialog]').waitFor();
      await settle(page);
    },
  },
  {
    name: 'setup with an error', worker: 'out', options: { unpaired: true, pairError: 'pairing_code_invalid' }, primary: '.k-connect',
    reach: async (page) => {
      await screenIs(page, 'setup');
      await page.locator('#k-pair-input').fill('ABCDE23456');
      await settle(page);
      await tap(page, '.k-connect');
      await page.locator('[data-setup-error]').waitFor();
      await settle(page);
    },
  },
  // Switch work mid-shift (AP-2): the working screen with Switch work, the job list, the
  // first-minute wait, and the confirmation.
  {
    name: 'worker: working with Switch work', worker: 'workingSwitch', primary: '[data-kiosk-action="switchWork"]',
    reach: async (page) => { await signIn(page); await settle(page); },
  },
  {
    name: 'switch work', worker: 'workingSwitch', primary: '[data-kiosk-switch-tile]',
    reach: async (page) => { await signIn(page); await step(page, '[data-kiosk-action="switchWork"]', 'switchWork'); await settle(page); },
  },
  {
    name: 'switch work: first-minute wait', worker: 'workingSwitchWait', primary: '[data-kiosk-back]',
    reach: async (page) => {
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await page.locator('[data-kiosk-switch-wait]').waitFor();
      await settle(page);
    },
  },
  // One other job: the confirmation with Switch and Cancel, and its first-minute wait.
  {
    name: 'switch work: confirm the only other job', worker: 'twoJobsEarly', primary: '[data-kiosk-answer]',
    reach: async (page) => {
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await page.locator('[data-kiosk-switch-confirm]').waitFor();
      await settle(page);
    },
  },
  {
    name: 'switch work: confirm, first-minute wait', worker: 'twoJobsWait', primary: '[data-kiosk-answer]',
    reach: async (page) => {
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await page.locator('[data-kiosk-switch-wait]').waitFor();
      await settle(page);
    },
  },
  {
    name: 'switch work: saved', worker: 'workingSwitch', primary: '[data-kiosk-switch-done]',
    reach: async (page) => {
      await signIn(page);
      await step(page, '[data-kiosk-action="switchWork"]', 'switchWork');
      await step(page, '[data-kiosk-switch-tile="41"]');
      await page.locator('[data-kiosk-switched]').waitFor();
      await settle(page);
    },
  },
  // Every time clock locked by a manager (Lock all, AP-2): its own words, never wrong PINs.
  {
    name: 'manager-locked stop', worker: 'out', primary: 'main h1',
    options: { lock: { state: 'paused', scope: 'company', paused_until: null, retry_after_seconds: 3600, requires_manager: true, trigger: 'manager_lock' } },
    reach: async (page) => { await screenIs(page, 'stop'); await settle(page); await page.locator('main[data-manager-lock]').waitFor(); },
  },
  // Paused by a manager until 11:00, with the server's clock showing (4.16).
  {
    name: 'paused stop', worker: 'out', primary: 'main h1',
    options: { lock: { state: 'paused', scope: 'device', paused_until: '2026-12-07T11:00:00+10:00', retry_after_seconds: null, requires_manager: false } },
    reach: async (page) => { await screenIs(page, 'stop'); await settle(page); await page.locator('[data-kiosk-clock]').filter({ hasText: /\d/ }).waitFor({ state: 'attached' }); },
  },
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

/** Check 8: opening each <details> leaves its summary where it was, then closes it again. */
async function detailsFindings(page: Page): Promise<string[]> {
  const out: string[] = [];
  const summaries = page.locator('.kiosk details > summary');
  for (let i = 0; i < await summaries.count(); i++) {
    const summary = summaries.nth(i);
    if (!(await summary.isVisible())) continue;
    // Where a screen scrolls (+40% on the smallest phone), bring the row into view first, so the
    // click's own scroll isn't read as the row moving.
    await summary.scrollIntoViewIfNeeded();
    const before = await summary.boundingBox();
    await summary.click();
    await advance(page, 50);
    const after = await summary.boundingBox();
    if (before && after && (Math.abs(after.y - before.y) > 1 || Math.abs(after.x - before.x) > 1)) {
      out.push(`details moved on open | "${(await summary.textContent())?.trim()}" ${Math.round(before.y)} → ${Math.round(after.y)}`);
    }
    await summary.click();
    await advance(page, 50);
  }
  return out;
}

/** Checks 1–7 in the page; each finding is one line, `check | detail`. */
async function layoutFindings(page: Page, opts: { mayScroll: boolean; sideways: boolean; primary: string; min: { control: number; key: number; tile: number } }): Promise<string[]> {
  return page.evaluate(({ mayScroll, sideways, primary, min }) => {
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
    /**
     * Whether any box around `el` cuts it off, checking every one up to the body on each axis
     * whose overflow isn't visible: 'clip' if a box hides part of it, 'scroll' if the only
     * boxes it's outside scroll (then the scroller's own box is what has to fit further out),
     * null when it's wholly inside them all.
     */
    const cutBy = (el: Element): 'scroll' | 'clip' | null => {
      let r = el.getBoundingClientRect();
      let cut: 'scroll' | null = null;
      for (let p = el.parentElement; p && p !== document.body; p = p.parentElement) {
        const cs = getComputedStyle(p);
        const pr = p.getBoundingClientRect();
        const outY = r.top < pr.top - 1 || r.bottom > pr.bottom + 1;
        const outX = r.left < pr.left - 1 || r.right > pr.right + 1;
        let scrolled = false;
        for (const [overflow, out] of [[cs.overflowY, outY], [cs.overflowX, outX]] as const) {
          if (overflow === 'visible' || !out) continue;
          if (!/(auto|scroll)/.test(overflow)) return 'clip';
          scrolled = true;
        }
        if (scrolled) {
          cut = 'scroll';
          r = pr;
        }
      }
      return cut;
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

    // 5. On compact landscape screens (<= 600 px tall, including sideways phones and 900×540),
    // no break button is taller than Clock out, the primary above it.
    const clockOut = document.querySelector<HTMLElement>('[data-kiosk-action="clockOut"]');
    if (sideways && clockOut && visible(clockOut)) {
      for (const brk of Array.from(document.querySelectorAll<HTMLElement>('[data-kiosk-break-type]')).filter(visible)) {
        if (brk.getBoundingClientRect().height > clockOut.getBoundingClientRect().height + 1) out.push(`break taller than Clock out | "${label(brk)}"`);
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

const CONFIGS = [
  ...FIT_VIEWPORTS.flatMap((vp) => TEXT_SIZES.map((text) => ({ vp, text }))),
  ...SAFARI_VIEWPORTS.map((vp) => ({ vp, text: TEXT_SIZES[0] })),
];

for (const { vp, text } of CONFIGS) {
  {
    const config = `${vp.name} ${text.name}`;
    test.describe(`kiosk layout and axe ${config} ${viewportTag(vp)}`, () => {
      useKioskContext(vp);

      for (const s of STATES) {
        test(s.name, async ({ page }) => {
          const errors = collectErrors(page);
          if ('transition' in s) {
            const t = TRANSITIONS.find((x) => x.id === s.transition);
            if (!t) throw new Error(`no transition ${s.transition}`);
            const state = await openKiosk(page, { worker: t.worker, pseudo: text.pseudo, ...t.options });
            await reachTrigger(page, state, t);
            if (s.at === 'to') {
              await tapAt(page, centerOf(await boxOf(page, t.trigger)));
              await screenIs(page, t.to);
              await settle(page);
            }
          } else {
            const state = await openKiosk(page, { worker: s.worker, pseudo: text.pseudo, ...s.options });
            await s.reach(page, state);
          }

          const findings = (await layoutFindings(page, {
            mayScroll: mayScroll(vp, text),
            sideways: vp.width > vp.height && vp.height <= 600,
            primary: s.primary,
            min: MINIMUMS[vp.name],
          })).map((f) => `${s.name} | ${f}`);
          const axe = await axeScan(page);
          expect(axe.passes.length + axe.violations.length, 'axe evaluated its rules').toBeGreaterThan(0);
          for (const v of axe.violations) {
            for (const node of v.nodes) findings.push(`${s.name} | axe ${v.id} | ${node.target.join(' ')}`);
          }
          findings.push(...(await detailsFindings(page)).map((f) => `${s.name} | ${f}`));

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
