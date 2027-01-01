import { useCallback, useLayoutEffect, useRef } from 'react';

// Only an open popover can be hidden, and a browser (or jsdom) without popovers has nothing to hide.
function hidePopover(menu: HTMLElement | null) {
  if (menu && typeof menu.hidePopover === 'function' && menu.matches(':popover-open')) menu.hidePopover();
}

/**
 * A button's menu, shown in the top layer (`popover="manual"`) so no Card or
 * scroll area clips it. Opening moves focus into it, arrow keys, Home and End
 * move between its `role="menuitem"` entries, Escape and Tab close it and put
 * focus back on the button, and a press or focus elsewhere closes it.
 */
export function usePopoverMenu({ open, setOpen, available = true }: {
  open: boolean;
  setOpen: (open: boolean) => void;
  /** False closes the menu: nothing to offer, or the button is busy. */
  available?: boolean;
}) {
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const menuRef = useRef<HTMLDivElement | null>(null);
  const initialFocus = useRef<'first' | 'last'>('first');

  const closeMenu = useCallback((restoreFocus = false) => {
    // Hide synchronously so a containing Dialog's Tab trap sees the closed menu.
    hidePopover(menuRef.current);
    setOpen(false);
    if (restoreFocus) triggerRef.current?.focus({ preventScroll: true });
  }, [setOpen]);

  useLayoutEffect(() => {
    if (!open) return;
    if (!available) {
      closeMenu();
      return;
    }
    const menu = menuRef.current;
    const trigger = triggerRef.current;
    if (!menu || !trigger) return;

    // The top layer escapes Card stacking contexts and overflow, while
    // retaining DOM ancestry for modal inertness, focus traps, and accessible names.
    menu.showPopover?.();
    const positionMenu = () => {
      const viewport = window.visualViewport;
      const leftEdge = (viewport?.offsetLeft ?? 0) + 8;
      const topEdge = (viewport?.offsetTop ?? 0) + 8;
      const rightEdge = leftEdge + (viewport?.width ?? window.innerWidth) - 16;
      const bottomEdge = topEdge + (viewport?.height ?? window.innerHeight) - 16;
      const anchor = trigger.getBoundingClientRect();
      const width = Math.min(256, Math.max(0, rightEdge - leftEdge));
      menu.style.width = `${width}px`;
      menu.style.maxHeight = 'none';
      const height = menu.getBoundingClientRect().height;
      const below = Math.max(0, bottomEdge - anchor.bottom - 8);
      const above = Math.max(0, anchor.top - topEdge - 8);
      const placeAbove = below < height && above > below;
      // A button scrolled out of sight leaves more room on one side than the screen has.
      const availableHeight = Math.min(placeAbove ? above : below, bottomEdge - topEdge);
      menu.style.maxHeight = `${availableHeight}px`;
      menu.style.left = `${Math.max(leftEdge, Math.min(anchor.right - width, rightEdge - width))}px`;
      menu.style.top = `${Math.max(topEdge, Math.min(
        placeAbove ? anchor.top - 8 - Math.min(height, availableHeight) : anchor.bottom + 8,
        bottomEdge - Math.min(height, availableHeight),
      ))}px`;
    };
    positionMenu();

    const items = () => Array.from(menu.querySelectorAll<HTMLElement>('[role="menuitem"]'));
    const focusItem = (index: number) => {
      const buttons = items();
      const item = buttons[(index + buttons.length) % buttons.length];
      item?.focus({ preventScroll: true });
      if (item) {
        const itemBounds = item.getBoundingClientRect();
        const menuBounds = menu.getBoundingClientRect();
        if (itemBounds.top < menuBounds.top) menu.scrollTop -= menuBounds.top - itemBounds.top;
        else if (itemBounds.bottom > menuBounds.bottom) menu.scrollTop += itemBounds.bottom - menuBounds.bottom;
      }
    };
    focusItem(initialFocus.current === 'last' ? items().length - 1 : 0);

    const handlePointerDown = (event: PointerEvent) => {
      const target = event.target as Node;
      if (!menu.contains(target) && !trigger.contains(target)) closeMenu();
    };
    const handleFocusIn = (event: FocusEvent) => {
      const target = event.target as Node;
      if (!menu.contains(target) && !trigger.contains(target)) closeMenu();
    };
    const handleKeyDown = (event: KeyboardEvent) => {
      if (!menu.contains(event.target as Node) && !trigger.contains(event.target as Node)) return;
      if (event.key === 'Escape') {
        event.preventDefault();
        // Run before Dialog's document capture listener: Escape closes this menu first.
        event.stopPropagation();
        closeMenu(true);
      } else if (event.key === 'Tab') {
        // Resume normal tab order at the trigger, including the parent Dialog's trap.
        closeMenu(true);
      } else if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
        event.preventDefault();
        event.stopPropagation();
        const current = items().indexOf(document.activeElement as HTMLElement);
        focusItem(event.key === 'Home' ? 0 : event.key === 'End' ? items().length - 1
          : current + (event.key === 'ArrowDown' ? 1 : -1));
      }
    };
    const handleScroll = (event: Event) => {
      if (!menu.contains(event.target as Node)) positionMenu();
    };
    const observer = typeof ResizeObserver === 'function' ? new ResizeObserver(positionMenu) : null;
    observer?.observe(trigger);
    observer?.observe(menu);
    window.addEventListener('resize', positionMenu);
    window.addEventListener('scroll', handleScroll, true);
    window.visualViewport?.addEventListener('resize', positionMenu);
    window.visualViewport?.addEventListener('scroll', positionMenu);
    window.addEventListener('pointerdown', handlePointerDown, true);
    window.addEventListener('focusin', handleFocusIn);
    window.addEventListener('keydown', handleKeyDown, true);
    return () => {
      observer?.disconnect();
      window.removeEventListener('resize', positionMenu);
      window.removeEventListener('scroll', handleScroll, true);
      window.visualViewport?.removeEventListener('resize', positionMenu);
      window.visualViewport?.removeEventListener('scroll', positionMenu);
      window.removeEventListener('pointerdown', handlePointerDown, true);
      window.removeEventListener('focusin', handleFocusIn);
      window.removeEventListener('keydown', handleKeyDown, true);
      hidePopover(menu);
    };
  }, [open, available, closeMenu]);

  return { triggerRef, menuRef, initialFocus, closeMenu };
}
