import { useEffect, useLayoutEffect, useRef, type DependencyList, type RefObject } from 'react';

// How far everything holding an element is scrolled: the app's main panel on
// a computer, the page itself on a phone. Read straight from the boxes, so a
// scroll the browser hasn't announced yet still counts.
function scrolledBy(element: HTMLElement): number {
  let total = window.scrollY;
  // The page's own scroll is window.scrollY; <html> reports it again.
  for (let box = element.parentElement; box && box !== document.documentElement; box = box.parentElement) total += box.scrollTop;
  return total;
}

// The box to scroll: the nearest one that scrolls, or the page.
function scrollerOf(element: HTMLElement): HTMLElement | Window {
  for (let box = element.parentElement; box; box = box.parentElement) {
    const { overflowY } = getComputedStyle(box);
    if (/(auto|scroll)/.test(overflowY) && box.scrollHeight > box.clientHeight) return box;
  }
  return window;
}

// The band of the screen a person can see: inside the box that scrolls, and
// above an open phone keyboard (the visual viewport).
function visibleBand(scroller: HTMLElement | Window): { top: number; bottom: number } {
  let top = 0;
  let bottom = window.innerHeight;
  if (scroller !== window) {
    const rect = (scroller as HTMLElement).getBoundingClientRect();
    top = Math.max(top, rect.top);
    bottom = Math.min(bottom, rect.bottom);
  }
  const viewport = window.visualViewport;
  if (viewport) {
    top = Math.max(top, viewport.offsetTop);
    bottom = Math.min(bottom, viewport.offsetTop + viewport.height);
  }
  return { top, bottom };
}

type Seen = { element: HTMLElement; top: number };
type Note = { seen: Seen[]; scrolled: number };

// Where each section inside the box sits on screen now.
function noteOf(box: HTMLElement | null): Note | null {
  return box ? {
    seen: Array.from(box.querySelectorAll<HTMLElement>('fieldset')).map(element => ({ element, top: element.getBoundingClientRect().top })),
    scrolled: scrolledBy(box),
  } : null;
}

/**
 * Keeps what a person is looking at where it is on screen when `deps` change
 * something above it, so a choice they're about to tap doesn't jump away.
 * After each render and scroll it notes where each section (fieldset) inside
 * `root` sits. After a change, it takes the first section that was on screen
 * and was pushed, and scrolls by however far it was pushed. A section that
 * wasn't on screen (scrolled past, below the box that scrolls, or under the
 * keyboard) is never held, so nothing moves for something nobody could see.
 */
export function useSteadyBelow(root: RefObject<HTMLElement | null>, deps: DependencyList): void {
  const last = useRef<Note | null>(null);
  const mounted = useRef(false);
  useEffect(() => {
    const onChange = (): void => { last.current = noteOf(root.current); };
    // Scroll events don't bubble, but they pass window on the way down.
    window.addEventListener('scroll', onChange, { capture: true, passive: true });
    window.addEventListener('resize', onChange);
    window.visualViewport?.addEventListener('resize', onChange);
    return () => {
      window.removeEventListener('scroll', onChange, { capture: true });
      window.removeEventListener('resize', onChange);
      window.visualViewport?.removeEventListener('resize', onChange);
    };
  }, [root]);
  useLayoutEffect(() => {
    const box = root.current;
    if (!mounted.current || !box) { mounted.current = true; return; }
    if (!last.current) return;
    // Any scroll since the last note moves everything alike; take it off.
    const scrolledSince = scrolledBy(box) - last.current.scrolled;
    const scroller = scrollerOf(box);
    const band = visibleBand(scroller);
    for (const { element, top } of last.current.seen) {
      if (!element.isConnected) continue;
      const wasOnScreen = top - scrolledSince;
      if (wasOnScreen < band.top || wasOnScreen >= band.bottom) continue;
      const shift = element.getBoundingClientRect().top - wasOnScreen;
      if (Math.abs(shift) < 1) continue;
      scroller.scrollBy(0, shift);
      return;
    }
  // eslint-disable-next-line react-hooks/exhaustive-deps -- runs only when the caller's inputs change
  }, deps);
  // After every render, so a change the caller didn't list isn't counted next time.
  useLayoutEffect(() => { last.current = noteOf(root.current); });
}
