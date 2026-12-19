import { ApiError, getApiBaseUrl, parseContentDispositionFilename, readApiError, type BlobDownload } from '@/services/api';
import { supportToken } from '@/support/grant';
import { trackedFetch } from '@/lib/tracked-fetch';

export interface DownloadRequest {
  method: 'GET' | 'POST';
  params?: Record<string, string>;
  body?: Record<string, unknown>;
}

/**
 * A raw download request carrying the given session token, for
 * useStepUpRequest: when the API asks for a fresh second factor, Clerk prompts
 * and the request goes out again with a new token.
 */
export function sendDownloadRequest(
  token: string,
  companyId: number,
  path: string,
  { method, params, body }: DownloadRequest,
): Promise<Response> {
  // A support view is read-only. This raw request skips fetchWithFeedback, so refuse here too.
  if (supportToken) return Promise.reject(new ApiError('This support session is view only.', 403));

  const query = params && Object.keys(params).length > 0 ? `?${new URLSearchParams(params).toString()}` : '';
  return trackedFetch(`${getApiBaseUrl()}${path}${query}`, {
    method,
    cache: 'no-store',
    redirect: 'error',
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      'X-Company-Id': String(companyId),
      ...(method === 'POST' ? { 'Content-Type': 'application/json' } : {}),
    },
    body: method === 'POST' ? JSON.stringify(body ?? {}) : undefined,
  });
}

/** The file from a download response, or the API's error. */
export async function readDownload(response: Response, { readOnly = false } = {}): Promise<BlobDownload> {
  // useStepUpRequest has already raised any second-step prompt the API asked for.
  if (!response.ok) throw await readApiError(response, { readOnly, notifyMfa: false });

  return {
    blob: await response.blob(),
    filename: parseContentDispositionFilename(response.headers.get('Content-Disposition')),
  };
}
