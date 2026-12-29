import type { FocusEvent } from 'react';

// Space kept between a focused box and a fixed column or title row.
const GAP = 8;

function isStickyLeft(cell: Element): boolean {
  if (cell.hasAttribute('data-sticky-left')) return true;
  const style = getComputedStyle(cell);
  return style.position === 'sticky' && style.left !== 'auto';
}

function isStickyTop(cell: Element): boolean {
  const style = getComputedStyle(cell);
  return style.position === 'sticky' && style.top !== 'auto';
}

/**
 * Scroll `container` so `target` is not hidden under a fixed first column or
 * a fixed title row. Browsers scroll a focused box into the scroll area, but
 * they don't know a sticky cell covers part of it.
 */
export function revealFocusedCell(container: HTMLElement, target: HTMLElement): void {
  const row = target.closest('tr');
  if (!row || !container.contains(row)) return;
  const box = target.getBoundingClientRect();
  const area = container.getBoundingClientRect();
  const visibleLeft = area.left + container.clientLeft;
  const visibleRight = visibleLeft + container.clientWidth;
  const visibleTop = area.top + container.clientTop;

  const ownCell = Array.from(row.children).find(cell => cell.contains(target));
  if (ownCell && !isStickyLeft(ownCell)) {
    let leftEdge = visibleLeft;
    for (const cell of Array.from(row.children)) {
      if (cell !== ownCell && isStickyLeft(cell)) leftEdge = Math.max(leftEdge, cell.getBoundingClientRect().right);
    }
    if (box.left < leftEdge + GAP) container.scrollLeft -= leftEdge + GAP - box.left;
    else if (box.right > visibleRight - GAP) container.scrollLeft += box.right - (visibleRight - GAP);
  }

  const head = container.querySelector('thead');
  if (head && !head.contains(target)) {
    const headCell = head.querySelector('th');
    const topEdge = headCell && isStickyTop(headCell) ? Math.max(visibleTop, head.getBoundingClientRect().bottom) : visibleTop;
    if (box.top < topEdge + GAP) container.scrollTop -= topEdge + GAP - box.top;
  }
}

/** Focus handler for a table's scroll box: runs now and after the browser's own scroll. */
export function keepFocusedCellInView(event: FocusEvent<HTMLElement>): void {
  const container = event.currentTarget;
  const target = event.target;
  if (!(target instanceof HTMLElement) || target === container) return;
  revealFocusedCell(container, target);
  requestAnimationFrame(() => {
    if (document.activeElement === target) revealFocusedCell(container, target);
  });
}
