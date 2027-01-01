import { useEffect, useRef, useState } from 'react';
import { hasTaxNumber } from '@/lib/tax-practice';
import { useTaxNumberCheck } from './useTaxFind';

const searchable = (text: string): string => (hasTaxNumber(text) ? '' : text.trim());

/**
 * A list's search box. It searches after a short pause, and never for text
 * with a tax number in it: the search is part of a web address. The box keeps
 * that text, the list shows as if nothing was searched, and the page says why.
 *
 * asked: the search in use now, from the address or the page's state.
 * onSearch: what to do with a new one. Keep it the same between renders.
 */
export function useListSearch(asked: string, onSearch: (query: string) => void, waitMs = 300): {
  text: string;
  setText: (text: string) => void;
  /** What to ask the server for. */
  query: string;
  /** The box has a tax number in it: show NO_TAX_NUMBERS. */
  taxNumber: boolean;
} {
  const [text, setText] = useState(asked);
  const { taxNumber } = useTaxNumberCheck(text);
  // The search this box last sent, so its own answer landing never overwrites what's being typed.
  const sent = useRef<string>(undefined);
  // Back, a shared link or "Clear filters" changes the box.
  useEffect(() => {
    if (asked === sent.current) return;
    sent.current = undefined;
    setText(asked);
  }, [asked]);
  useEffect(() => {
    const wanted = searchable(text);
    if (wanted === asked) return undefined;
    const search = () => {
      sent.current = wanted;
      onSearch(wanted);
    };
    // A link with a tax number in it: out of the address now, not after a pause.
    if (hasTaxNumber(asked)) {
      search();
      return undefined;
    }
    const timer = globalThis.setTimeout(search, waitMs);
    return () => globalThis.clearTimeout(timer);
  }, [text, asked, onSearch, waitMs]);
  return { text, setText, query: searchable(asked), taxNumber };
}
