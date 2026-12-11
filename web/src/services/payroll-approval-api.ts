import { ApiError, getApiBaseUrl } from '@/services/api';
import { supportToken } from '@/support/grant';
import { trackedFetch } from '@/lib/tracked-fetch';

export function sendPayrollApprovalRequest(
  token: string,
  companyId: number | null | undefined,
  path: string,
  method: 'POST' | 'PUT' | 'PATCH',
  body: object,
  baseUrl = getApiBaseUrl(),
): Promise<Response> {
  // A support view is read-only. This raw request skips fetchWithFeedback, so refuse here too.
  if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));

  return trackedFetch(`${baseUrl}${path}`, {
    method,
    cache: 'no-store',
    redirect: 'error',
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(companyId ? { 'X-Company-Id': String(companyId) } : {}),
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(body),
  });
}
