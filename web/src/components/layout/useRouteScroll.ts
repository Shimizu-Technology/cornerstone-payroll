import { useContext, useEffect, useLayoutEffect, useRef } from 'react';
import { UNSAFE_DataRouterStateContext, useLocation, useNavigationType } from 'react-router';
import { appScroller, onAppScroll } from '@/lib/app-scroll';

/** How long a restore or a section link waits for the page's data to arrive. */
const SETTLE_MS = 3000;
/** Frames a restored place must hold, with the page's height unchanged, before it counts as settled. */
const HELD_FRAMES = 8;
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
    // height stayed the same for a few frames (a page still loading can grow
    // past the place and then shift, moving it), the time runs out, or the
    // person scrolls.
    const settle = (step: () => boolean): void => {
      let held = step() ? 1 : 0;
      let height = appScroller().scrollHeight;
      let frame = 0;
      const started = performance.now();
      const key = location.key;
      const stop = (save: boolean): void => {
        window.cancelAnimationFrame(frame);
        STOP_EVENTS.forEach(name => window.removeEventListener(name, stoppedByPerson, true));
        if (settling.current === stop) settling.current = null;
        if (save) positions.set(key, appScroller().scrollTop);
      };
      // The person scrolled or pressed something: where they are now is the place.
      const stoppedByPerson = (): void => stop(true);
      const tick = (): void => {
        const done = step();
        const now = appScroller().scrollHeight;
        held = done && now === height ? held + 1 : 0;
        height = now;
        if (held >= HELD_FRAMES || performance.now() - started > SETTLE_MS) stop(true);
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
      } else if (!previous || previous.pathname !== location.pathname) {
        // Nothing saved for this entry (never scrolled, or the tab was reloaded): its top.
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
