import { useCallback, useRef, useState } from 'react';
import { nonEmployeeChecksApi } from '@/services/api';

/**
 * The check number a new paper payment is offered before saving. Nothing is
 * reserved: the form shows it, and saving it is what uses it. refresh()
 * resolves to the new suggestion, so a form can fill an untouched field with
 * it; it resolves to null when it couldn't be loaded, or when the person
 * edited the number (markEdited) while it loaded, so a late answer never
 * overwrites a number they typed or cleared on purpose.
 */
export function useCheckNumberSuggestion() {
  const [suggested, setSuggested] = useState<string | null>(null);
  const request = useRef(0);
  const edits = useRef(0);

  const markEdited = useCallback(() => { edits.current++; }, []);

  const refresh = useCallback(async (): Promise<string | null> => {
    const id = ++request.current;
    const editsAtStart = edits.current;
    try {
      const response = await nonEmployeeChecksApi.nextCheckNumber();
      if (id !== request.current) return null;
      setSuggested(response.suggested_check_number);
      return edits.current === editsAtStart ? response.suggested_check_number : null;
    } catch {
      if (id === request.current) setSuggested(null);
      return null;
    }
  }, []);

  const reset = useCallback(() => {
    request.current++;
    setSuggested(null);
  }, []);

  return { suggested, setSuggested, refresh, reset, markEdited };
}
