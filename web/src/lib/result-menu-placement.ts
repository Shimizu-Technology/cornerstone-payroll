/**
 * Keeps a row's "More actions" menu on screen. The results list scrolls inside
 * a fixed-height box, so a menu hung below a bottom row was cut off (round 1,
 * O1 and O2). Place it against the screen and open it upward when there's no
 * room below.
 */
export function placeResultMenu(details: HTMLDetailsElement, scrollTarget?: Document | Element): void {
  const trigger = details.querySelector('summary');
  const menu = details.querySelector<HTMLElement>('[data-result-menu-panel]');
  if (!trigger || !menu) return;
  if (!details.open) {
    menu.style.cssText = '';
    return;
  }
  const viewport = window.visualViewport;
  const leftEdge = (viewport?.offsetLeft ?? 0) + 8;
  const topEdge = (viewport?.offsetTop ?? 0) + 8;
  const rightEdge = leftEdge + (viewport?.width ?? window.innerWidth) - 16;
  const bottomEdge = topEdge + (viewport?.height ?? window.innerHeight) - 16;
  const anchor = trigger.getBoundingClientRect();
  if (scrollTarget) {
    const clip = scrollTarget instanceof Element ? scrollTarget.getBoundingClientRect() : null;
    if (anchor.bottom <= Math.max(topEdge, clip?.top ?? topEdge) ||
        anchor.top >= Math.min(bottomEdge, clip?.bottom ?? bottomEdge) ||
        anchor.right <= Math.max(leftEdge, clip?.left ?? leftEdge) ||
        anchor.left >= Math.min(rightEdge, clip?.right ?? rightEdge)) {
      details.open = false;
      return;
    }
  }
  menu.style.position = 'fixed';
  menu.style.right = 'auto';
  menu.style.maxHeight = 'none';
  const { width, height } = menu.getBoundingClientRect();
  const below = Math.max(0, bottomEdge - anchor.bottom - 4);
  const above = Math.max(0, anchor.top - topEdge - 4);
  const placeAbove = below < height && above > below;
  const room = placeAbove ? above : below;
  const shown = Math.min(height, room);
  menu.style.maxHeight = `${room}px`;
  menu.style.left = `${Math.max(leftEdge, Math.min(anchor.right - width, rightEdge - width))}px`;
  menu.style.top = `${placeAbove ? anchor.top - 4 - shown : anchor.bottom + 4}px`;
}
