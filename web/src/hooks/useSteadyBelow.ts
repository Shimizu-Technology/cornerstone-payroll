import { useEffect, useLayoutEffect, useRef, type DependencyList, type RefObject } from 'react';

// How far everything holding the anchor is scrolled: the app's main panel on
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

/**
 * Keeps `anchor` where it is on screen when `deps` change something above it,
 * so a choice the person is about to tap below doesn't jump away. It notes
 * where the anchor was on screen after each render and each scroll, and after
 * a change scrolls by however far the change pushed it. A scroll the browser
 * hasn't announced yet is taken off first. Only an anchor that was below the
 * top of the screen is held; one scrolled past is left alone.
 */
export function useSteadyBelow(anchor: RefObject<HTMLElement | null>, deps: DependencyList): void {
  const last = useRef<{ top: number; scrolled: number } | null>(null);
  const mounted = useRef(false);
  useEffect(() => {
    const note = (): void => {
      const element = anchor.current;
      last.current = element ? { top: element.getBoundingClientRect().top, scrolled: scrolledBy(element) } : null;
    };
    // Scroll events don't bubble, but they pass window on the way down.
    window.addEventListener('scroll', note, { capture: true, passive: true });
    window.addEventListener('resize', note);
    return () => {
      window.removeEventListener('scroll', note, { capture: true });
      window.removeEventListener('resize', note);
    };
  }, [anchor]);
  useLayoutEffect(() => {
    const element = anchor.current;
    if (!mounted.current || !element) { mounted.current = true; return; }
    if (!last.current) return;
    // Where the person saw it: its last place, moved by any scroll since.
    const wasOnScreen = last.current.top - (scrolledBy(element) - last.current.scrolled);
    const shift = element.getBoundingClientRect().top - wasOnScreen;
    if (wasOnScreen > 0 && Math.abs(shift) >= 1) scrollerOf(element).scrollBy(0, shift);
  // eslint-disable-next-line react-hooks/exhaustive-deps -- runs only when the caller's inputs change
  }, deps);
  // After every render, so a change the caller didn't list isn't counted next time.
  useLayoutEffect(() => {
    const element = anchor.current;
    last.current = element ? { top: element.getBoundingClientRect().top, scrolled: scrolledBy(element) } : null;
  });
}
