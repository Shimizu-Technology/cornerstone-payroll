/**
 * The element that scrolls an app page. From the lg breakpoint the shell keeps
 * the sidebar fixed and scrolls <main>; below it the document scrolls, so iOS
 * Safari can collapse its toolbars and paint the page to the bottom edge.
 */
export function appScroller(from?: Element | null): HTMLElement {
  const main = from?.closest('main') ?? document.querySelector('main');
  if (main instanceof HTMLElement) {
    const { overflowY } = getComputedStyle(main);
    if (overflowY === 'auto' || overflowY === 'scroll') return main;
  }
  return (document.scrollingElement as HTMLElement | null) ?? document.documentElement;
}

/**
 * Calls `onScroll` when the app page scrolls, whichever element scrolls it,
 * and when the window crosses the lg breakpoint: the scroller swaps then, and
 * the old one can reset to the top without firing a scroll event.
 */
export function onAppScroll(from: Element | null | undefined, onScroll: () => void): () => void {
  const main = from?.closest('main') ?? document.querySelector('main');
  const wide = window.matchMedia?.('(min-width: 64rem)');
  window.addEventListener('scroll', onScroll, { passive: true });
  main?.addEventListener('scroll', onScroll, { passive: true });
  wide?.addEventListener?.('change', onScroll);
  return () => {
    window.removeEventListener('scroll', onScroll);
    main?.removeEventListener('scroll', onScroll);
    wide?.removeEventListener?.('change', onScroll);
  };
}
