import { useCallback, useEffect, useRef, useState } from 'react';

/**
 * A form's draft of part of a tax return. When the return changes (another
 * panel saved, or a payment sync reloaded it) every field the user hasn't
 * edited follows the new return, and every field they have edited keeps its
 * unsaved value, so a save never sends a stale copy of someone else's change.
 * Call settle() just before handing the saved return back, so the form
 * follows it in full again. With the draft that was sent, a field edited
 * again while the save was running keeps what was typed since.
 */
export function useReturnDraft<S, T extends object>(source: S, fromSource: (source: S) => T) {
  const [draft, setDraft] = useState<T>(() => fromSource(source));
  const edited = useRef(new Set<keyof T>());
  const latest = useRef(draft);
  latest.current = draft;

  useEffect(() => {
    setDraft((current) => {
      const next = fromSource(source);
      edited.current.forEach((key) => { next[key] = current[key]; });
      return next;
    });
  }, [source, fromSource]);

  const edit = useCallback((changes: Partial<T>) => {
    (Object.keys(changes) as (keyof T)[]).forEach((key) => edited.current.add(key));
    setDraft((current) => ({ ...current, ...changes }));
  }, []);

  const settle = useCallback((sent?: T) => {
    edited.current.forEach((key) => { if (!sent || latest.current[key] === sent[key]) edited.current.delete(key); });
  }, []);

  return { draft, edit, settle };
}
