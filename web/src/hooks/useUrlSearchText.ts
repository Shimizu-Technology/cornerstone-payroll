import { useEffect, useRef, useState } from 'react';
import { useSearchParams } from 'react-router';

export const URL_SEARCH_TEXT_DELAY_MS = 250;

/**
 * A search box whose text also lives in the web address (`?search=`). The box
 * keeps its own copy of the text, so fast typing never loses letters while the
 * address catches up a moment later. Back, Forward and "Clear filters" change
 * the address under the box, and the box follows. Same pattern as
 * ManagedCompaniesTable's search.
 *
 * Writing the address keeps the other filters, clears `page`, and replaces the
 * history entry instead of adding one per letter.
 */
export function useUrlSearchText(key = 'search', delayMs = URL_SEARCH_TEXT_DELAY_MS): [string, (value: string) => void] {
  const [params, setParams] = useSearchParams();
  const query = params.get(key) ?? '';
  const [text, setText] = useState(query);
  // The value this box last wrote, so its own debounced write landing never overwrites what's being typed.
  const written = useRef<string | null>(null);

  useEffect(() => {
    if (query === written.current) return;
    written.current = null;
    setText(query);
  }, [query]);

  useEffect(() => {
    if (text === query) return;
    const timer = window.setTimeout(() => {
      written.current = text;
      setParams((current) => {
        const next = new URLSearchParams(current);
        if (text) next.set(key, text); else next.delete(key);
        next.delete('page');
        return next;
      }, { replace: true });
    }, delayMs);
    return () => window.clearTimeout(timer);
  }, [delayMs, key, query, setParams, text]);

  return [text, setText];
}
