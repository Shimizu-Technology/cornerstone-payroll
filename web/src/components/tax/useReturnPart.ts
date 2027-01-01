import { useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { useLocation, useNavigationType } from 'react-router';
import { hasSavedPlace } from '@/components/layout/useRouteScroll';

/** The parts an address can open: /tax/returns/:id/<part>. */
export const RETURN_PARTS = ['income', 'fees', 'documents', 'consents', 'history'] as const;
export type ReturnPart = typeof RETURN_PARTS[number];

export const returnPartHeadingId = (part: string) => `tax-return-${part}`;

/** How long cards above may still be loading and pushing the part down. */
const SETTLE_MS = 6_000;

/**
 * Takes the reader to one part of the return: its heading goes to the top of
 * the screen (below the phone's top bar) and has the focus. Cards above it
 * may still be loading, so it is lined up again as they grow, until the
 * reader scrolls, types or taps. Back and Forward go to where the page was
 * left instead.
 */
export function useLandOnPart(page: RefObject<HTMLElement | null>, returnId: number, part: ReturnPart | undefined, ready: boolean): void {
  const location = useLocation();
  const navigationType = useNavigationType();
  const returning = useRef(false);
  returning.current = navigationType === 'POP' && hasSavedPlace(location);
  useEffect(() => {
    if (!part || !ready || returning.current) return undefined;
    const heading = document.getElementById(returnPartHeadingId(part));
    const root = page.current;
    if (!heading || !root) return undefined;
    const line = () => (heading.closest('section') ?? heading).scrollIntoView?.({ block: 'start', behavior: 'instant' });
    line();
    heading.focus({ preventScroll: true });
    if (typeof ResizeObserver === 'undefined') return undefined;
    const observer = new ResizeObserver(line);
    const stop = () => {
      observer.disconnect();
      window.clearTimeout(timer);
      STOPS.forEach((name) => window.removeEventListener(name, stop, true));
    };
    const STOPS = ['wheel', 'touchstart', 'pointerdown', 'keydown'] as const;
    const timer = window.setTimeout(stop, SETTLE_MS);
    STOPS.forEach((name) => window.addEventListener(name, stop, { capture: true, passive: true }));
    observer.observe(root);
    return stop;
  }, [page, returnId, part, ready]);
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
