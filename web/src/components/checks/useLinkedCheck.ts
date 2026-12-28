import { useCallback } from 'react';
import { useSearchParams } from 'react-router';

/**
 * ?check=<paycheck id> lands the Paychecks tab on that check; &lost=1 also
 * opens its Lost check, once: the request is dropped from the address after.
 */
export function useLinkedCheck() {
  const [searchParams, setSearchParams] = useSearchParams();
  const linkedCheckId = Number(searchParams.get('check')) || null;
  const openLost = searchParams.get('lost') === '1';
  const onLinkedLostOpened = useCallback(() => {
    setSearchParams((previous) => {
      const next = new URLSearchParams(previous);
      next.delete('lost');
      return next;
    }, { replace: true });
  }, [setSearchParams]);
  return { linkedCheckId, openLost, onLinkedLostOpened };
}
