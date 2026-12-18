import { useEffect, useRef, type RefObject } from 'react';

// How long the linked payment stays pinned while the panels above it
// (liabilities, the check register) finish loading and change height.
export const SETTLE_MS = 4000;
const INTERRUPTIONS = ['wheel', 'touchstart', 'keydown', 'pointerdown'] as const;

// The app's top bar (phones) and the page header (wide screens) stick to the
// top while the page scrolls. Land below whichever of them is pinned.
function stickyCover() {
  let cover = 0;
  document.querySelectorAll<HTMLElement>('[data-app-top-bar], [data-page-header]').forEach(bar => {
    if (getComputedStyle(bar).position === 'sticky') cover += bar.getBoundingClientRect().height;
  });
  return cover;
}

/**
 * Brings a linked payment into view once it has loaded, so a link from
 * another page lands on the payment and not at the top of the page.
 *
 * It lands once per payment id. Until the panels above settle, a change in
 * the page's height brings it back into view, unless the person has started
 * scrolling, typing or clicking.
 */
export function useScrollToLinkedPayment(
  target: RefObject<HTMLElement | null>,
  page: RefObject<HTMLElement | null>,
  paymentId: number | null,
  ready: boolean,
) {
  const landedOn = useRef<number | null>(null);

  useEffect(() => {
    if (!paymentId) landedOn.current = null;
  }, [paymentId]);

  useEffect(() => {
    const element = target.current;
    if (!paymentId || !ready || !element || landedOn.current === paymentId) return;
    landedOn.current = paymentId;
    const land = () => {
      element.style.scrollMarginTop = `${Math.round(stickyCover()) + 12}px`;
      if (typeof element.scrollIntoView === 'function') element.scrollIntoView({ block: 'start' });
    };
    land();

    const observer = typeof ResizeObserver === 'function' && page.current ? new ResizeObserver(land) : null;
    if (page.current) observer?.observe(page.current);
    const stop = () => {
      observer?.disconnect();
      window.clearTimeout(timer);
      INTERRUPTIONS.forEach(type => window.removeEventListener(type, stop, true));
    };
    const timer = window.setTimeout(stop, SETTLE_MS);
    INTERRUPTIONS.forEach(type => window.addEventListener(type, stop, { capture: true, passive: true }));
    return stop;
  }, [page, paymentId, ready, target]);
}
