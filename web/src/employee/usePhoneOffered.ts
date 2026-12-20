import { useEffect, useState } from 'react';
import { createEmployeeApi } from './api';
import { API_BASE_URL } from './config';
import { useBrand } from './contexts';

/**
 * Whether to offer a phone number: where the employer allows it, and on the
 * shared address, where the employer isn't known yet, only once some employer
 * does. Until the API says so, or if it can't, the answer is no.
 */
export function usePhoneOffered(): boolean {
  const brand = useBrand();
  const [anywhere, setAnywhere] = useState(false);
  useEffect(() => {
    if (!brand.isFallback) return;
    const controller = new AbortController();
    createEmployeeApi({ baseUrl: API_BASE_URL, getToken: async () => null }).phoneSignInAvailable(controller.signal)
      .then((available) => { if (!controller.signal.aborted) setAnywhere(available); }, () => undefined);
    return () => controller.abort();
  }, [brand.isFallback]);
  return brand.phoneSignIn === true || (brand.isFallback && anywhere);
}
