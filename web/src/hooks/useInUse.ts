import { useLayoutEffect, useRef, useState, type RefObject } from 'react';

/** How long after the last touch, key, scroll or mouse move something still counts as being used. */
export const IN_USE_MS = 15_000;
const ACTIVITY = ['pointerdown', 'pointermove', 'keydown', 'wheel', 'touchmove'] as const;

/**
 * A picker or a text box counts for as long as the cursor is in it. Anything
 * else counts while the keyboard is on it, but not after a click or a tap: the
 * browser leaves the cursor there long after the person has moved on.
 */
function holdsFocus(element: Element | null): boolean {
  if (!element) return false;
  if (element.matches('select, textarea, input:not([type="checkbox"])')) return true;
  try {
    return element.matches(':focus-visible');
  } catch {
    return true;
  }
}

/**
 * Whether someone is using what's inside `ref` right now: the cursor (or an
 * open picker) is in it, or they touched it, scrolled over it or moved the
 * mouse on it in the last few seconds. A page that refreshes itself asks this
 * before it moves anything.
 */
export function useInUse(ref: RefObject<HTMLElement | null>, enabled = true): boolean {
  const [focused, setFocused] = useState(false);
  const [active, setActive] = useState(false);
  const timer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);

  useLayoutEffect(() => {
    const element = ref.current;
    if (!enabled || !element) return undefined;
    const onActivity = () => {
      clearTimeout(timer.current);
      timer.current = setTimeout(() => setActive(false), IN_USE_MS);
      setActive(true);
    };
    const look = (target: Element | null) => setFocused(target !== null && target !== element && element.contains(target) && holdsFocus(target));
    const onFocusIn = (event: FocusEvent) => look(event.target as Element);
    const onFocusOut = (event: FocusEvent) => look(event.relatedTarget as Element | null);
    look(element.ownerDocument.activeElement);
    ACTIVITY.forEach((name) => element.addEventListener(name, onActivity, { passive: true }));
    element.addEventListener('focusin', onFocusIn);
    element.addEventListener('focusout', onFocusOut);
    return () => {
      clearTimeout(timer.current);
      ACTIVITY.forEach((name) => element.removeEventListener(name, onActivity));
      element.removeEventListener('focusin', onFocusIn);
      element.removeEventListener('focusout', onFocusOut);
      setFocused(false);
      setActive(false);
    };
  }, [ref, enabled]);

  return focused || active;
}
