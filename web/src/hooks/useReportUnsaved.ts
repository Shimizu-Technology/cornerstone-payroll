import { useEffect } from 'react';

/** Tells the page whether this part holds unsaved input, and clears it when the part goes away. */
export function useReportUnsaved(unsaved: boolean, onUnsavedChange?: (unsaved: boolean) => void): void {
  useEffect(() => { onUnsavedChange?.(unsaved); }, [onUnsavedChange, unsaved]);
  useEffect(() => () => onUnsavedChange?.(false), [onUnsavedChange]);
}
