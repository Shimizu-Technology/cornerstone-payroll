import type { FocusEvent } from 'react';

// Space kept between a focused box and a fixed column or title row.
const GAP = 8;

function isStickyLeft(cell: Element): boolean {
  if (cell.hasAttribute('data-sticky-left')) return true;
  const style = getComputedStyle(cell);
  return style.position === 'sticky' && Boolean(style.left) && style.left !== 'auto';
}

function isStickyTop(cell: Element): boolean {
  const style = getComputedStyle(cell);
  return style.position === 'sticky' && Boolean(style.top) && style.top !== 'auto';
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
    const fixedCells = Array.from(row.children).filter(isStickyLeft);
    if (fixedCells.length) {
      const leftEdge = Math.max(visibleLeft, ...fixedCells.map(cell => cell.getBoundingClientRect().right)) + GAP;
      // If the box is too wide to fit, keep its start clear of the fixed column.
      const shift = box.left - leftEdge;
      if (shift < 0) container.scrollLeft += shift;
      else if (box.right > visibleRight - GAP) container.scrollLeft += Math.min(shift, box.right - (visibleRight - GAP));
    }
  }

  const head = container.querySelector('thead');
  if (head && !head.contains(target)) {
    const fixedTitles = Array.from(head.querySelectorAll('th')).filter(isStickyTop);
    if (fixedTitles.length) {
      const topEdge = Math.max(visibleTop, ...fixedTitles.map(cell => cell.getBoundingClientRect().bottom)) + GAP;
      if (box.top < topEdge) container.scrollTop -= topEdge - box.top;
    }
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
