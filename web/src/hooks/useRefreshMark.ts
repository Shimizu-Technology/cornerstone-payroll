import { createContext, useCallback, useContext, useEffect, useRef } from 'react';

/** True while what a page shows came from the page reading itself again, not from something a person did on it. */
export const ReadByItself = createContext(false);

/**
 * For a card that reads its list again when the page changes. Called as the
 * read starts, it says whether the page did that by itself, so the audit log
 * doesn't show it as a person opening the card. The first read and a read
 * somebody asked for (a new `asked`) always count as theirs.
 */
export function useRefreshMark(loaded: boolean, asked: number | string = 0): () => boolean {
  const byItself = useContext(ReadByItself);
  const latest = useRef({ byItself, loaded, asked });
  const readFor = useRef(asked);
  useEffect(() => { latest.current = { byItself, loaded, asked }; });
  // Effects run in order, and the one above is registered first, so the values are this render's.
  return useCallback(() => {
    const now = latest.current;
    const same = readFor.current === now.asked;
    readFor.current = now.asked;
    return now.byItself && now.loaded && same;
  }, []);
}
