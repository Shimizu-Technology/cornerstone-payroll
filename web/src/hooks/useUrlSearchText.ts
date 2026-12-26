import { useCallback, useEffect, useRef, useState } from 'react';

export const URL_SEARCH_TEXT_DELAY_MS = 250;

/**
 * A search box whose text also lives in the web address. The box shows its own
 * copy of the text right away, and the address follows a moment later, so fast
 * typing never loses letters while the address catches up. A change to the
 * address from somewhere else (Back, "Clear filters") shows in the box unless
 * the person is still typing.
 *
 * `commit` writes the text to the address; it should replace the history entry.
 */
export function useUrlSearchText(
  urlValue: string,
  commit: (value: string) => void,
  delayMs = URL_SEARCH_TEXT_DELAY_MS,
): [string, (value: string) => void] {
  const [text, setText] = useState(urlValue);
  const pending = useRef<string | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const commitRef = useRef(commit);
  const urlRef = useRef(urlValue);

  useEffect(() => {
    commitRef.current = commit;
  });

  useEffect(() => {
    urlRef.current = urlValue;
    if (pending.current === null) {
      setText(urlValue);
    } else if (pending.current === urlValue && timer.current === null) {
      pending.current = null;
    }
  }, [urlValue]);

  useEffect(() => () => {
    if (timer.current !== null) clearTimeout(timer.current);
  }, []);

  const change = useCallback((value: string) => {
    setText(value);
    pending.current = value;
    if (timer.current !== null) clearTimeout(timer.current);
    timer.current = setTimeout(() => {
      timer.current = null;
      // Already in the address: nothing will change there to confirm it.
      if (urlRef.current === value) pending.current = null;
      else commitRef.current(value);
    }, delayMs);
  }, [delayMs]);

  return [text, change];
}
