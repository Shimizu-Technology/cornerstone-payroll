import { useCallback, useState } from 'react';

/**
 * Keeps what's on screen where it is while someone is using it. `value` is the
 * newest answer and `shape` names what's in it, in order (its IDs). A new value
 * of the same shape shows at once, since nothing moves. One with another shape
 * waits until `inUse` ends or the person asks for it with `showLatest`. Pass the
 * same `value` object until there is a new answer.
 */
export function useHeld<T>(value: T, shape: string, inUse: boolean): { shown: T; held: boolean; showLatest: () => void } {
  const [kept, setKept] = useState({ value, shape });
  // Worked out while rendering, so the old order never flashes back after the new one.
  const current = !inUse || kept.shape === shape;
  if (current && (kept.value !== value || kept.shape !== shape)) setKept({ value, shape });
  const showLatest = useCallback(() => setKept({ value, shape }), [value, shape]);
  return { shown: current ? value : kept.value, held: !current, showLatest };
}
