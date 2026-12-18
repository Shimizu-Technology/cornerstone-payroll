import { useCallback, useRef, useState } from 'react';
import { nonEmployeeChecksApi } from '@/services/api';

/**
 * The check number a new paper payment is offered before saving. Nothing is
 * reserved: the form shows it, and saving it is what uses it. refresh()
 * resolves to the new suggestion (or null when it couldn't be loaded), so a
 * form can fill an untouched field with it.
 */
export function useCheckNumberSuggestion() {
  const [suggested, setSuggested] = useState<string | null>(null);
  const request = useRef(0);

  const refresh = useCallback(async (): Promise<string | null> => {
    const id = ++request.current;
    try {
      const response = await nonEmployeeChecksApi.nextCheckNumber();
      if (id !== request.current) return null;
      setSuggested(response.suggested_check_number);
      return response.suggested_check_number;
    } catch {
      if (id === request.current) setSuggested(null);
      return null;
    }
  }, []);

  const reset = useCallback(() => {
    request.current++;
    setSuggested(null);
  }, []);

  return { suggested, setSuggested, refresh, reset };
}
