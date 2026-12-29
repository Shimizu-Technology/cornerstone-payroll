// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { placeResultMenu } from './result-menu-placement';

function rect(top: number, left: number, width: number, height: number): DOMRect {
  return { top, left, width, height, right: left + width, bottom: top + height, x: left, y: top, toJSON: () => ({}) } as DOMRect;
}

function menuAt(triggerTop: number) {
  const details = document.createElement('details');
  details.innerHTML = '<summary>More actions</summary><div data-result-menu-panel><button>Correct</button></div>';
  document.body.append(details);
  const summary = details.querySelector('summary')!;
  const panel = details.querySelector<HTMLElement>('[data-result-menu-panel]')!;
  vi.spyOn(summary, 'getBoundingClientRect').mockReturnValue(rect(triggerTop, 900, 44, 44));
  vi.spyOn(panel, 'getBoundingClientRect').mockReturnValue(rect(0, 0, 192, 160));
  details.open = true;
  return { details, panel };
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
    const { details, panel } = menuAt(100);
    placeResultMenu(details);
    expect(Number.parseFloat(panel.style.left) + 192).toBeLessThanOrEqual(382);
  });

  it('closes when the trigger scrolls out of the results table', () => {
    const { details } = menuAt(100);
    const scroller = document.createElement('div');
    document.body.append(scroller);
    scroller.append(details);
    vi.spyOn(scroller, 'getBoundingClientRect').mockReturnValue(rect(200, 0, 1280, 400));
    placeResultMenu(details, scroller);
    expect(details.open).toBe(false);
  });

  it('clears its placement when closed', () => {
    const { details, panel } = menuAt(100);
    placeResultMenu(details);
    details.open = false;
    placeResultMenu(details);
    expect(panel.getAttribute('style')).toBeFalsy();
  });
});
