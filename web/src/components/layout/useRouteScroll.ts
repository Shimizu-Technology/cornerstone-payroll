import { useContext, useEffect, useLayoutEffect, useRef } from 'react';
import { UNSAFE_DataRouterStateContext, useLocation, useNavigationType } from 'react-router';
import { appScroller, onAppScroll } from '@/lib/app-scroll';

/** How long a restore or a section link waits for the page's data to arrive. */
const SETTLE_MS = 3000;
/** How long a restored place must hold, with the page's height unchanged, before it counts as settled. */
const HOLD_MS = 150;
/**
 * A page that came back shorter than it was left can't reach the place; once
 * its height has held this long with the scroller at the bottom, that is
 * where it stays (long enough for most pages to finish loading).
 */
const CLAMPED_HOLD_MS = 750;
const STOP_EVENTS = ['wheel', 'touchstart', 'pointerdown', 'keydown'] as const;

// Where each history entry was scrolled to, by location key, for this tab.
const positions = new Map<string, number>();

type Seen = { key: string; pathname: string; hash: string };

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
 * - A link to a section (#id) goes to it once it has rendered.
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
    if (settling.current || !seen.current) return;
    positions.set(seen.current.key, appScroller().scrollTop);
  }), []);

  useEffect(() => () => settling.current?.(false), []);

  useLayoutEffect(() => {
    const previous = seen.current;
    // The same entry again (the effect re-ran for another reason): a restore still running carries on.
    if (previous?.key === location.key) return;
    // Another entry: a restore still running stops, and its page keeps the place saved for it.
    settling.current?.(false);
    seen.current = { key: location.key, pathname: location.pathname, hash: location.hash };

    // Tries `step` now and each frame after, until it has held while the page's
    // height stayed the same (a page still loading can grow past the place and
    // then shift, moving it), the page stops at its bottom short of the place,
    // the time runs out, or the person scrolls, clicks or presses a key.
    const settle = (step: () => boolean): void => {
      step();
      let height = appScroller().scrollHeight;
      let steadySince = performance.now();
      let frame = 0;
      const started = steadySince;
      const key = location.key;
      const stop = (save: boolean): void => {
        window.cancelAnimationFrame(frame);
        STOP_EVENTS.forEach(name => window.removeEventListener(name, stoppedByPerson, true));
        if (settling.current === stop) settling.current = null;
        if (save) positions.set(key, appScroller().scrollTop);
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
        const steady = now - steadySince;
        const atBottom = scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 1;
        if ((done && steady >= HOLD_MS) || (!done && atBottom && steady >= CLAMPED_HOLD_MS) || now - started > SETTLE_MS) stop(true);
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
      const saved = positions.get(location.key);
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
      }
      return;
    }

    if (location.hash && (!previous || previous.hash !== location.hash || previous.pathname !== location.pathname)) {
      settle(toHash);
      return;
    }

    if (previous && previous.pathname !== location.pathname && !preventScrollReset) {
      appScroller().scrollTop = 0;
    }
  }, [location.key, location.pathname, location.hash, navigationType, preventScrollReset]);
}
