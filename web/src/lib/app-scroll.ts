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
 * Calls `onScroll` when the app page scrolls, whichever element scrolls it
 * (the scroller changes when the window crosses the lg breakpoint).
 */
export function onAppScroll(from: Element | null | undefined, onScroll: () => void): () => void {
  const main = from?.closest('main') ?? document.querySelector('main');
  window.addEventListener('scroll', onScroll, { passive: true });
  main?.addEventListener('scroll', onScroll, { passive: true });
  return () => {
    window.removeEventListener('scroll', onScroll);
    main?.removeEventListener('scroll', onScroll);
  };
}
