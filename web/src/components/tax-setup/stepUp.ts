import { isReverificationCancelledError } from '@clerk/react/errors';
import { isReverificationErrorBody, STEP_UP_INCOMPLETE_MESSAGE } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';

export const STEP_UP_CANCELLED_MESSAGE = 'Sign-in check cancelled. Nothing was changed.';

export interface StepUpFailure {
  status: number;
  code?: string;
  message: string;
  body: unknown;
}

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === 'object' ? value as Record<string, unknown> : {};
}

/** A step-up write's response: the JSON body, or what went wrong in plain English. */
export async function readStepUpResponse<T>(response: Response, fallback: string): Promise<{ ok: true; body: T } | { ok: false; failure: StepUpFailure }> {
  const body: unknown = await response.json().catch(() => null);
  if (response.ok) return { ok: true, body: body as T };
  const data = record(body);
  const code = typeof data.code === 'string' ? data.code : undefined;
  const raw = data.error;
  const server = Array.isArray(raw) ? raw.map(String).join(' ') : typeof raw === 'string' && raw.trim() ? raw : undefined;
  let message = server ?? fallback;
  if (response.status === 403 && isReverificationErrorBody(body)) message = STEP_UP_INCOMPLETE_MESSAGE;
  else if (response.status === 401) message = 'Your sign-in has ended, so nothing was saved. Sign in again, then try again.';
  else if (response.status === 429) message = 'Too many tries in a short time, so nothing was saved. Wait a minute, then try again.';
  else if (code === 'view_as_forbidden') message = 'Support views can’t change Tax Practice settings. Nothing was changed.';
  else if (response.status >= 500) message = `${server ?? 'The server couldn’t confirm the change.'} Reload to see where it stands before trying again.`;
  return { ok: false, failure: { status: response.status, code, message, body } };
}

/** A thrown step-up error (a closed prompt, a dropped connection) in plain English. */
export function stepUpThrownMessage(error: unknown, fallback: string): string {
  if (isReverificationCancelledError(error)) return STEP_UP_CANCELLED_MESSAGE;
  if (error instanceof ApiError) return error.message;
  return fallback;
}
