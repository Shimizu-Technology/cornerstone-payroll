/**
 * Keeps a row's "More actions" menu on screen. The results list scrolls inside
 * a fixed-height box, so a menu hung below a bottom row was cut off (round 1,
 * O1 and O2). Place it against the screen and open it upward when there's no
 * room below.
 */
const SMALLEST_MENU = 48;
const sides = new WeakMap<HTMLDetailsElement, 'above' | 'below'>();

export function placeResultMenu(details: HTMLDetailsElement): void {
  const trigger = details.querySelector('summary');
  const menu = details.querySelector<HTMLElement>('[data-result-menu-panel]');
  if (!trigger || !menu) return;
  if (!details.open) {
    menu.style.cssText = '';
    sides.delete(details);
    return;
  }
  const viewport = window.visualViewport;
  const left = viewport?.offsetLeft ?? 0;
  const top = viewport?.offsetTop ?? 0;
  const right = left + (viewport?.width ?? window.innerWidth);
  const bottom = top + (viewport?.height ?? window.innerHeight);
  const anchor = trigger.getBoundingClientRect();
  const x = anchor.left + anchor.width / 2;
  const y = anchor.top + anchor.height / 2;
  if (!anchor.width || !anchor.height || x < left || x >= right || y < top || y >= bottom ||
      (document.elementFromPoint && !trigger.contains(document.elementFromPoint(x, y)))) {
    const returnFocus = menu.contains(document.activeElement);
    details.open = false;
    sides.delete(details);
    if (returnFocus) trigger.focus({ preventScroll: true });
    return;
  }
  menu.style.position = 'fixed';
  menu.style.right = 'auto';
  const { width, height } = menu.getBoundingClientRect();
  const fullHeight = Math.max(height, menu.scrollHeight + menu.offsetHeight - menu.clientHeight);
  const below = Math.max(0, bottom - 8 - anchor.bottom - 4);
  const above = Math.max(0, anchor.top - top - 8 - 4);
  // Stay on the side first chosen while it can still show a button; otherwise
  // the row has scrolled to that edge and the menu would shrink to nothing.
  const side = sides.get(details);
  const sideRoom = side === 'above' ? above : below;
  const placeAbove = side && sideRoom >= Math.min(fullHeight, SMALLEST_MENU) ? side === 'above' : below < fullHeight && above > below;
  sides.set(details, placeAbove ? 'above' : 'below');
  const room = placeAbove ? above : below;
  const shown = Math.min(fullHeight, room);
  menu.style.maxHeight = `${room}px`;
  menu.style.left = `${Math.max(left + 8, Math.min(anchor.right - width, right - 8 - width))}px`;
  menu.style.top = `${placeAbove ? anchor.top - 4 - shown : anchor.bottom + 4}px`;
}
