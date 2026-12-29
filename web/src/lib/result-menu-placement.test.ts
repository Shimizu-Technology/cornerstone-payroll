// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { placeResultMenu } from './result-menu-placement';

function rect(top: number, left: number, width: number, height: number): DOMRect {
  return { top, left, width, height, right: left + width, bottom: top + height, x: left, y: top, toJSON: () => ({}) } as DOMRect;
}

function menuAt(triggerTop: number, triggerLeft = 900) {
  const details = document.createElement('details');
  details.innerHTML = '<summary>More actions</summary><div data-result-menu-panel><button>Correct</button></div>';
  document.body.append(details);
  const summary = details.querySelector('summary')!;
  const panel = details.querySelector<HTMLElement>('[data-result-menu-panel]')!;
  const measure = vi.spyOn(summary, 'getBoundingClientRect').mockReturnValue(rect(triggerTop, triggerLeft, 44, 44));
  vi.spyOn(panel, 'getBoundingClientRect').mockReturnValue(rect(0, 0, 192, 160));
  details.open = true;
  return { details, panel, summary, measure };
}

describe('placeResultMenu', () => {
  afterEach(() => { document.body.innerHTML = ''; vi.restoreAllMocks(); });

  it('opens below a row with room under it', () => {
    vi.spyOn(window, 'innerHeight', 'get').mockReturnValue(800);
    vi.spyOn(window, 'innerWidth', 'get').mockReturnValue(1280);
    const { details, panel } = menuAt(100);
    placeResultMenu(details);
    expect(panel.style.position).toBe('fixed');
    expect(panel.style.top).toBe('148px');
    expect(panel.style.left).toBe('752px');
  });

  it('opens above the last row on the screen instead of being cut off', () => {
    vi.spyOn(window, 'innerHeight', 'get').mockReturnValue(800);
    vi.spyOn(window, 'innerWidth', 'get').mockReturnValue(1280);
    const { details, panel } = menuAt(740);
    placeResultMenu(details);
    expect(Number.parseFloat(panel.style.top) + 160).toBeLessThanOrEqual(740);
    expect(Number.parseFloat(panel.style.top)).toBeGreaterThanOrEqual(8);
  });

  it('stays inside a phone screen on the right edge', () => {
    vi.spyOn(window, 'innerHeight', 'get').mockReturnValue(844);
    vi.spyOn(window, 'innerWidth', 'get').mockReturnValue(390);
    const { details, panel } = menuAt(100, 344);
    placeResultMenu(details);
    expect(Number.parseFloat(panel.style.left) + 192).toBeLessThanOrEqual(382);
  });

  it.each([rect(100, 900, 0, 0), rect(-60, 900, 44, 44)])('closes when the trigger is hidden or off screen', (anchor) => {
    const { details, measure } = menuAt(100);
    measure.mockReturnValue(anchor);
    placeResultMenu(details);
    expect(details.open).toBe(false);
  });

  it('closes when the trigger is covered and restores focus without scrolling', () => {
    const { details, panel, summary } = menuAt(100);
    const original = Object.getOwnPropertyDescriptor(document, 'elementFromPoint');
    Object.defineProperty(document, 'elementFromPoint', { configurable: true, value: () => document.body });
    try {
      panel.querySelector('button')!.focus();
      const focus = vi.spyOn(summary, 'focus');
      placeResultMenu(details);
      expect(details.open).toBe(false);
      expect(focus).toHaveBeenCalledWith({ preventScroll: true });
      expect(document.activeElement).toBe(summary);
    } finally {
      if (original) Object.defineProperty(document, 'elementFromPoint', original);
      else Reflect.deleteProperty(document, 'elementFromPoint');
    }
  });

  it('keeps the chosen side and scroll position as room on that side changes', () => {
    vi.spyOn(window, 'innerHeight', 'get').mockReturnValue(800);
    const { details, panel, measure } = menuAt(100);
    placeResultMenu(details);
    panel.scrollTop = 24;
    measure.mockReturnValue(rect(690, 900, 44, 44));
    placeResultMenu(details);
    expect(panel.style.top).toBe('738px');
    expect(panel.scrollTop).toBe(24);
  });

  it.each([[100, 748, 'above'], [740, 12, 'below']])('switches sides when a row opened at %i scrolls to %i', (opened, scrolled, side) => {
    vi.spyOn(window, 'innerHeight', 'get').mockReturnValue(800);
    const { details, panel, measure } = menuAt(opened);
    placeResultMenu(details);
    measure.mockReturnValue(rect(scrolled, 900, 44, 44));
    placeResultMenu(details);
    expect(details.open).toBe(true);
    expect(Number.parseFloat(panel.style.maxHeight)).toBeGreaterThanOrEqual(160);
    const top = Number.parseFloat(panel.style.top);
    if (side === 'above') expect(top + 160).toBeLessThanOrEqual(scrolled);
    else expect(top).toBeGreaterThanOrEqual(scrolled + 44);
  });

  it('clears its placement when closed', () => {
    const { details, panel } = menuAt(100);
    placeResultMenu(details);
    details.open = false;
    placeResultMenu(details);
    expect(panel.getAttribute('style')).toBeFalsy();
  });
});
