import { useContext, useEffect, useLayoutEffect, useRef } from 'react';
import { UNSAFE_DataRouterStateContext, useLocation, useNavigationType } from 'react-router';
import { appScroller, onAppScroll } from '@/lib/app-scroll';

/** How long a restore or a section link waits for the page's data to arrive. */
const SETTLE_MS = 3000;
/** How long a restored place must hold, with the page's height unchanged, before it counts as settled. */
const HOLD_MS = 150;
const STOP_EVENTS = ['wheel', 'touchstart', 'pointerdown', 'keydown'] as const;

// Where each history entry was scrolled to, for this tab, by its slot.
const positions = new Map<string, number>();

// A plain <a href="#..."> adds an entry the router keys "default", like the
// page's own first entry, so an entry is its key and its address.
const slotOf = (location: { key: string; pathname: string; search: string; hash: string }): string =>
  `${location.key} ${location.pathname}${location.search}${location.hash}`;

/** Whether Back or Forward is taking this entry to a place it was left at, further down than its top. */
export const hasSavedPlace = (location: { key: string; pathname: string; search: string; hash: string }): boolean =>
  (positions.get(slotOf(location)) ?? 0) > 0;

type Seen = { slot: string; pathname: string; search: string; hash: string };

function hashTarget(hash: string): HTMLElement | null {
  try {
    return document.getElementById(decodeURIComponent(hash.slice(1)));
  } catch {
    return null;
  }
}

/**
 * Scrolling between app pages. The app scroller (the document on a phone,
 * <main> from the lg breakpoint, see appScroller) is one element for every
 * page, so without this a page opens wherever the last one was scrolled to.
 *
 * - Opening another page starts at the top, unless the link asks not to
 *   (preventScrollReset, as the workspace tabs do).
 * - Back and Forward return to where that page was left, or its top when
 *   nothing was saved for it (it was never scrolled, or the tab reloaded).
 * - A link to a section (#id) goes to it once it has rendered, however often it's pressed.
 * - A change to the query string alone (filters, a chosen row) keeps the place.
 */
export function useRouteScroll(): void {
  const location = useLocation();
  const navigationType = useNavigationType();
  const preventScrollReset = useContext(UNSAFE_DataRouterStateContext)?.preventScrollReset === true;
  const seen = useRef<Seen | null>(null);
  // Stops a restore in progress; `save` keeps where it got to as the entry's place.
  const settling = useRef<((save: boolean) => void) | null>(null);

  useEffect(() => {
    if (!('scrollRestoration' in window.history)) return undefined;
    const before = window.history.scrollRestoration;
    window.history.scrollRestoration = 'manual';
    return () => { window.history.scrollRestoration = before; };
  }, []);

  useEffect(() => onAppScroll(null, () => {
    // The browser can scroll to a plain #link's section before the router has
    // caught up: that place isn't the page's.
    if (settling.current || !seen.current || window.location.hash !== seen.current.hash) return;
    positions.set(seen.current.slot, appScroller().scrollTop);
  }), []);

  // Every plain #link entry to one section shares a slot. Pressing the link
  // means going to the section, not to where an earlier visit was left.
  useEffect(() => {
    const forget = (event: MouseEvent): void => {
      const link = event.target instanceof Element ? event.target.closest<HTMLAnchorElement>('a[href^="#"]') : null;
      if (link) positions.delete(slotOf({ key: 'default', pathname: window.location.pathname, search: window.location.search, hash: link.hash }));
    };
    document.addEventListener('click', forget, true);
    return () => document.removeEventListener('click', forget, true);
  }, []);

  useEffect(() => () => settling.current?.(false), []);

  useLayoutEffect(() => {
    const previous = seen.current;
    const slot = slotOf({ key: location.key, pathname: location.pathname, search: location.search, hash: location.hash });
    // The same entry again (the effect re-ran for another reason): a restore still running carries on.
    if (previous?.slot === slot) return;
    // Another entry: a restore still running stops, and its page keeps the place saved for it.
    settling.current?.(false);
    seen.current = { slot, pathname: location.pathname, search: location.search, hash: location.hash };

    // Tries `step` now and each frame after, until it has held while the page's
    // height stayed the same (a page still loading can grow past the place and
    // then shift, moving it), the time runs out, or the person scrolls, clicks
    // or presses a key. A page short of the place keeps trying: one still
    // loading looks the same as one that came back shorter.
    const settle = (step: () => boolean): void => {
      step();
      let height = appScroller().scrollHeight;
      let steadySince = performance.now();
      let frame = 0;
      const started = steadySince;
      const stop = (save: boolean): void => {
        window.cancelAnimationFrame(frame);
        STOP_EVENTS.forEach(name => window.removeEventListener(name, stoppedByPerson, true));
        if (settling.current === stop) settling.current = null;
        if (save) positions.set(slot, appScroller().scrollTop);
      };
      // The person took over. Nothing is saved here, so a click on a link
      // doesn't save a half-way place; their own scrolling saves as usual.
      const stoppedByPerson = (): void => stop(false);
      const tick = (): void => {
        const done = step();
        const scroller = appScroller();
        const now = performance.now();
        if (scroller.scrollHeight !== height) {
          height = scroller.scrollHeight;
          steadySince = now;
        }
        if ((done && now - steadySince >= HOLD_MS) || now - started > SETTLE_MS) stop(true);
        else frame = window.requestAnimationFrame(tick);
      };
      settling.current = stop;
      STOP_EVENTS.forEach(name => window.addEventListener(name, stoppedByPerson, { capture: true, passive: true }));
      frame = window.requestAnimationFrame(tick);
    };

    const toHash = (): boolean => {
      const target = hashTarget(location.hash);
      if (!target) return false;
      target.scrollIntoView?.({ block: 'start' });
      return true;
    };

    if (navigationType === 'POP') {
      const saved = positions.get(slot);
      if (saved != null) {
        settle(() => {
          const scroller = appScroller();
          scroller.scrollTop = saved;
          return Math.abs(scroller.scrollTop - saved) < 2;
        });
      } else if (location.hash) {
        settle(toHash);
      } else if (!previous || previous.pathname !== location.pathname || previous.hash !== location.hash) {
        // Nothing saved for this entry (never scrolled, or the tab was reloaded): its top.
        // Back from a section link on the same page counts too.
        appScroller().scrollTop = 0;
        positions.set(slot, 0);
      }
      return;
    }

    // Not when only the query changed: that keeps the place.
    if (location.hash && (!previous || previous.hash !== location.hash || previous.pathname !== location.pathname ||
        previous.search === location.search)) {
      settle(toHash);
      return;
    }

    if (previous && previous.pathname !== location.pathname && !preventScrollReset) {
      appScroller().scrollTop = 0;
    }
    // A new entry starts with a place of its own (the top, or the place it kept
    // when only the query changed or the link kept it), so Back to it returns there.
    positions.set(slot, appScroller().scrollTop);
  }, [location.key, location.pathname, location.search, location.hash, navigationType, preventScrollReset]);
}
