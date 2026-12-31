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
 * another page lands on the payment and not at the top of the page. The
 * employee form uses it the same way for its Mark inactive and Terminate step.
 *
 * It lands once per payment id. Until the panels above settle (SETTLE_MS
 * after landing), a change in the page's height brings it back into view,
 * unless the person has started scrolling, typing or clicking. An effect
 * cleanup (a re-render that is briefly not ready, or StrictMode's remount)
 * only detaches; the follow-up resumes for whatever time is left.
 */
export function useScrollToLinkedPayment(
  target: RefObject<HTMLElement | null>,
  page: RefObject<HTMLElement | null>,
  paymentId: number | null,
  ready: boolean,
) {
  // The payment landed on, when, and whether following it has ended.
  const landing = useRef<{ id: number; at: number; settled: boolean } | null>(null);

  // A different link (or none) forgets the last landing, even when that
  // link never loaded, so returning to an earlier link lands again.
  useEffect(() => {
    if (landing.current?.id !== paymentId) landing.current = null;
  }, [paymentId]);

  useEffect(() => {
    const element = target.current;
    if (!paymentId || !ready || !element) return;
    const land = () => {
      element.style.scrollMarginTop = `${Math.round(stickyCover()) + 12}px`;
      if (typeof element.scrollIntoView === 'function') element.scrollIntoView({ block: 'start' });
    };
    if (landing.current?.id !== paymentId) {
      landing.current = { id: paymentId, at: Date.now(), settled: false };
      land();
    }
    const current = landing.current;
    const remaining = SETTLE_MS - (Date.now() - current.at);
    if (current.settled || remaining <= 0) {
      current.settled = true;
      return;
    }

    const observer = typeof ResizeObserver === 'function' && page.current ? new ResizeObserver(land) : null;
    if (page.current) observer?.observe(page.current);
    const detach = () => {
      observer?.disconnect();
      window.clearTimeout(timer);
      INTERRUPTIONS.forEach(type => window.removeEventListener(type, settle, true));
    };
    const settle = () => {
      current.settled = true;
      detach();
    };
    const timer = window.setTimeout(settle, remaining);
    INTERRUPTIONS.forEach(type => window.addEventListener(type, settle, { capture: true, passive: true }));
    return detach;
  }, [page, paymentId, ready, target]);
}
