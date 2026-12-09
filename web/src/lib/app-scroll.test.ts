// @vitest-environment jsdom
import { afterEach, expect, it, vi } from 'vitest';
import { appScroller, onAppScroll } from './app-scroll';

afterEach(() => {
  document.body.innerHTML = '';
});

function renderMain(overflowY: string): HTMLElement {
  document.body.innerHTML = `<main style="overflow-y: ${overflowY}"><p id="inside">Page</p></main>`;
  return document.querySelector('main')!;
}

it('uses <main> when it scrolls, as the desktop shell does', () => {
  const main = renderMain('auto');
  expect(appScroller(document.getElementById('inside'))).toBe(main);
  expect(appScroller()).toBe(main);
});

it('uses the document when <main> does not scroll, as the phone shell does', () => {
  renderMain('visible');
  expect(appScroller(document.getElementById('inside'))).toBe(document.scrollingElement ?? document.documentElement);
});

it('hears scrolls from either scroller until cleaned up', () => {
  const main = renderMain('auto');
  const onScroll = vi.fn();
  const stop = onAppScroll(main, onScroll);
  main.dispatchEvent(new Event('scroll'));
  window.dispatchEvent(new Event('scroll'));
  expect(onScroll).toHaveBeenCalledTimes(2);
  stop();
  main.dispatchEvent(new Event('scroll'));
  window.dispatchEvent(new Event('scroll'));
  expect(onScroll).toHaveBeenCalledTimes(2);
});

it('hears the window cross the lg breakpoint, when the scroller swaps without a scroll event', () => {
  const main = renderMain('auto');
  let onBreakpoint: (() => void) | undefined;
  const originalMatchMedia = window.matchMedia;
  window.matchMedia = ((query: string) => ({
    media: query,
    matches: true,
    addEventListener: (_: string, listener: () => void) => { onBreakpoint = listener; },
    removeEventListener: (_: string, listener: () => void) => { if (onBreakpoint === listener) onBreakpoint = undefined; },
  })) as unknown as typeof window.matchMedia;
  const onScroll = vi.fn();
  const stop = onAppScroll(main, onScroll);
  onBreakpoint?.();
  expect(onScroll).toHaveBeenCalledTimes(1);
  stop();
  expect(onBreakpoint).toBeUndefined();
  window.matchMedia = originalMatchMedia;
});
