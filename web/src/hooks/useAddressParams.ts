import { useCallback, useLayoutEffect, useRef } from 'react';
import { useLocation, useNavigationType, useSearchParams } from 'react-router';

/** Changes the address and answers with the one asked for. It replaces the history entry unless told not to. */
export type ChangeAddress = (edit: (next: URLSearchParams) => void, replace?: boolean) => URLSearchParams;

/**
 * The filters in the web address, and a way to change them that builds on the
 * newest address asked for. The router draws a new address a moment after it
 * is asked for and hands out the one on screen until then, so a second change
 * in that moment (the search box, then a button) would undo the first.
 *
 * Back, Forward and links win over what was asked for here, drawn or not. To
 * tell them apart, each change made here has a number in its entry's state.
 */
export function useAddressParams(): [URLSearchParams, ChangeAddress] {
  const [params, setParams] = useSearchParams();
  const location = useLocation();
  const navigationType = useNavigationType();
  const newest = useRef(params);
  const asked = useRef(0);

  useLayoutEffect(() => {
    const drawn = (location.state as { asked?: number } | null)?.asked;
    const newerOnItsWay = navigationType !== 'POP' && drawn !== undefined && drawn < asked.current;
    if (!newerOnItsWay) newest.current = new URLSearchParams(location.search);
  }, [location, navigationType]);

  const change = useCallback<ChangeAddress>((edit, replace = true) => {
    const next = new URLSearchParams(newest.current);
    edit(next);
    newest.current = next;
    asked.current += 1;
    setParams(next, { replace, state: { asked: asked.current } });
    return next;
  }, [setParams]);

  return [params, change];
}
