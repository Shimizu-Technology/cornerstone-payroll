import { useContext, useEffect, useLayoutEffect, useRef } from 'react';
import { UNSAFE_DataRouterStateContext, useLocation, useNavigationType } from 'react-router';
import { appScroller, onAppScroll } from '@/lib/app-scroll';

/** How long a restore or a section link waits for the page's data to arrive. */
const SETTLE_MS = 3000;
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
 * - Back and Forward return to where that page was left.
 * - A link to a section (#id) goes to it once it has rendered.
 * - A change to the query string alone (filters, a chosen row) keeps the place.
 */
export function useRouteScroll(): void {
  const location = useLocation();
  const navigationType = useNavigationType();
  const preventScrollReset = useContext(UNSAFE_DataRouterStateContext)?.preventScrollReset === true;
  const seen = useRef<Seen | null>(null);
  const settling = useRef<(() => void) | null>(null);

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

  useEffect(() => () => settling.current?.(), []);

  useLayoutEffect(() => {
    // Ends any restore still running; it saves where the page it was for was left.
    settling.current?.();
    const previous = seen.current;
    seen.current = { key: location.key, pathname: location.pathname, hash: location.hash };

    // Tries `step` each frame until it reports done, the page settles, or the person scrolls.
    const settle = (step: () => boolean): void => {
      if (step()) return;
      let frame = 0;
      const started = performance.now();
      const stop = (): void => {
        window.cancelAnimationFrame(frame);
        STOP_EVENTS.forEach(name => window.removeEventListener(name, stop, true));
        if (settling.current === stop) settling.current = null;
        if (seen.current) positions.set(seen.current.key, appScroller().scrollTop);
      };
      const tick = (): void => {
        if (step() || performance.now() - started > SETTLE_MS) stop();
        else frame = window.requestAnimationFrame(tick);
      };
      settling.current = stop;
      STOP_EVENTS.forEach(name => window.addEventListener(name, stop, { capture: true, passive: true }));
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
