import { useLayoutEffect, type RefObject } from 'react';

/** Keeps a CSS variable at the height of a bar pinned to the top, so what sits below it can stick under it. */
export function useBarHeight(bar: RefObject<HTMLElement | null>, variable: string, shown: boolean): void {
  useLayoutEffect(() => {
    const node = bar.current;
    if (!shown || !node) return undefined;
    const root = document.documentElement;
    const update = () => root.style.setProperty(variable, `${node.offsetHeight}px`);
    update();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(update);
    observer?.observe(node);
    return () => {
      observer?.disconnect();
      root.style.removeProperty(variable);
    };
  }, [bar, variable, shown]);
}
