import { useCallback } from 'react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import { trackedFetch } from '@/lib/tracked-fetch';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { isReverificationErrorBody, STEP_UP_INCOMPLETE_MESSAGE } from '@/lib/useStepUpRequest';
import { ApiError, getActiveCompanyId, getApiBaseUrl, readApiError } from '@/services/api';
import { supportToken } from '@/support/grant';

export const STEP_UP_CANCELLED_MESSAGE = 'Sign-in check cancelled. Nothing was changed.';

/** Sends a POST for the selected company. Throws ApiError, as `api.post` does. */
export type SendPost = <T>(endpoint: string, body: unknown) => Promise<T>;

/**
 * `api.post` for changes that need a fresh sign-in check. When the server asks
 * for one, Clerk confirms it's the person and the same request is sent again.
 */
export function useStepUpPost(): SendPost {
  const send = useOptionalStepUpRequest(useCallback((token: string, endpoint: string, body: unknown, companyId: number | null) => {
    // A support view is read only, and this raw request skips the app's request wrapper.
    if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));
    return trackedFetch(`${getApiBaseUrl()}${endpoint}`, {
      method: 'POST',
      cache: 'no-store',
      redirect: 'error',
      headers: {
        'Content-Type': 'application/json',
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        ...(companyId ? { 'X-Company-Id': String(companyId) } : {}),
      },
      body: JSON.stringify(body),
    });
  }, []));

  return useCallback(async <T,>(endpoint: string, body: unknown): Promise<T> => {
    // The company is fixed here, so a retry after the prompt can't land on another one.
    const companyId = getActiveCompanyId();
    let response: Response;
    try {
      response = await send(endpoint, body, companyId);
    } catch (error) {
      // 403: the server refused the first try, so callers treat it as "nothing saved".
      if (isReverificationCancelledError(error)) throw new ApiError(STEP_UP_CANCELLED_MESSAGE, 403);
      throw error;
    }
    if (response.ok) return await response.json() as T;
    // The step-up hook already started the two-step sign-in flow when one is needed.
    const error = await readApiError(response, { notifyMfa: false });
    if (response.status === 403 && isReverificationErrorBody(error.data)) {
      throw new ApiError(STEP_UP_INCOMPLETE_MESSAGE, 403, undefined, error.data);
    }
    throw error;
  }, [send]);
}
