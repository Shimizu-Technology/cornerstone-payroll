import { createContext, useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { useLocation, useNavigationType } from 'react-router';
import { hasSavedPlace } from '@/components/layout/useRouteScroll';
import { appScroller, onAppScroll } from '@/lib/app-scroll';

/** The parts an address can open: /tax/returns/:id/<part>. */
export const RETURN_PARTS = ['income', 'fees', 'documents', 'consents', 'history'] as const;
export type ReturnPart = typeof RETURN_PARTS[number];

/** The cards that start folded (on a phone), and the one the address asked for, which doesn't. */
export const FoldedCards = createContext<{ parts: readonly string[]; asked?: string } | null>(null);

export const returnPartHeadingId = (part: string) => `tax-return-${part}`;

/** How long cards above may still be loading and pushing the part down. */
const SETTLE_MS = 6_000;

/**
 * Takes the reader to one part of the return: its heading goes to the top of
 * the screen (below the phone's top bar) and has the focus. Cards above it
 * may still be loading, so it is lined up again as they grow, until the
 * reader scrolls, types, taps or goes to another part. A link to the part
 * that is already open goes to it again. Back and Forward go to where the
 * page was left instead.
 */
export function useLandOnPart(page: RefObject<HTMLElement | null>, returnId: number, part: ReturnPart | undefined): void {
  const location = useLocation();
  const navigationType = useNavigationType();
  const arrival = useRef({ location, navigationType });
  arrival.current = { location, navigationType };
  const last = useRef<typeof location>(undefined);
  useEffect(() => {
    const { location: here, navigationType: how } = arrival.current;
    const before = last.current;
    last.current = here;
    // Opening or closing a form here changes only the address's query: the page stays where it is.
    if (before?.pathname === here.pathname && before.search !== here.search) return undefined;
    if (!part || (how === 'POP' && hasSavedPlace(here))) return undefined;
    const heading = document.getElementById(returnPartHeadingId(part));
    const root = page.current;
    if (!heading || !root) return undefined;
    const scroller = appScroller(root);
    const place = () => ({ at: scroller.scrollTop, height: scroller.scrollHeight });
    let left = place();
    const line = () => {
      (heading.closest('section') ?? heading).scrollIntoView?.({ block: 'start', behavior: 'instant' });
      left = place();
    };
    line();
    heading.focus({ preventScroll: true });
    if (typeof ResizeObserver === 'undefined') return undefined;
    // The browser would scroll by itself to hold whatever is at the top, which may be in the other column.
    const anchoring = scroller.style.overflowAnchor;
    scroller.style.overflowAnchor = 'none';
    const observer = new ResizeObserver(line);
    const stop = () => {
      observer.disconnect();
      stopListening();
      scroller.style.overflowAnchor = anchoring;
      window.clearTimeout(timer);
      STOPS.forEach((name) => window.removeEventListener(name, stop, true));
      root.removeEventListener('focusin', movedOn);
    };
    const movedOn = (event: FocusEvent) => { if (event.target !== heading) stop(); };
    // A scrollbar or a screen reader scrolls without any of the events below. The browser only does when the page gets shorter.
    const stopListening = onAppScroll(root, () => {
      const now = place();
      if (Math.abs(now.at - left.at) > 2 && now.height >= left.height) stop();
    });
    const STOPS = ['wheel', 'touchstart', 'pointerdown', 'keydown', 'input'] as const;
    const timer = window.setTimeout(stop, SETTLE_MS);
    STOPS.forEach((name) => window.addEventListener(name, stop, { capture: true, passive: true }));
    root.addEventListener('focusin', movedOn);
    // Each card on its own: one that grows in the shorter column moves what's below it without making the page taller.
    [root, ...root.querySelectorAll('[data-return-card]')].forEach((element) => observer.observe(element));
    return stop;
  }, [page, returnId, part, location.key]);
}

/** Whether an element has room for two columns. Measured before the first paint, so nothing jumps. */
export function useHasRoom(element: RefObject<HTMLElement | null>, minWidth: number, ready: boolean): boolean {
  const [room, setRoom] = useState(false);
  useLayoutEffect(() => {
    const node = element.current;
    if (!ready || !node || typeof ResizeObserver === 'undefined') return undefined;
    const measure = () => setRoom(node.clientWidth >= minWidth);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [element, minWidth, ready]);
  return room;
}
