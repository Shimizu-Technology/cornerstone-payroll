import { useEffect, useState, type RefObject } from 'react';

/**
 * True while a scrolling box has more below what shows. A laptop screen
 * (1280x800) cuts the side menu off mid-list with no sign it scrolls.
 */
export function useMoreBelow(ref: RefObject<HTMLElement | null>, deps: readonly unknown[] = []): boolean {
  const [more, setMore] = useState(false);
  useEffect(() => {
    const box = ref.current;
    if (!box) return;
    const update = (): void => setMore(box.scrollHeight - box.scrollTop - box.clientHeight > 8);
    update();
    box.addEventListener('scroll', update, { passive: true });
    window.addEventListener('resize', update);
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
    observer?.observe(box);
    // Folding a group changes the list's height, not the box's.
    for (const child of Array.from(box.children)) observer?.observe(child);
    return () => {
      box.removeEventListener('scroll', update);
      window.removeEventListener('resize', update);
      observer?.disconnect();
    };
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ref, ...deps]);
  return more;
}
