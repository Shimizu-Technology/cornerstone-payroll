import { useEffect, useState } from 'react';
import { ApiError } from '@/services/api';
import { remittanceQueueApi } from '@/services/remittance-queue';

/** Waits before retrying a failed check: a dropped request shouldn't hide the link for the whole session. */
const RETRY_DELAYS_MS = [2_000, 5_000, 15_000];

/**
 * Only a failed connection, a timeout, rate limiting, or a server error is worth asking again.
 * Any other 4xx is the server's answer: 404 in a support view, 403 without payroll access or
 * for another organization.
 */
function isTransientFailure(error: unknown): boolean {
  if (!(error instanceof ApiError)) return true;
  return error.status === 408 || error.status === 429 || error.status >= 500 || error.status === 0;
}

/**
 * True when at least one eligible live payroll client has the withheld-money queue
 * turned on for this staff member, the same check the Inbox uses before showing its
 * "Withheld money" link. A refusal (401/403/404 and other 4xx) means no link. A
 * transient failure is not an answer: it keeps the last answer, retries a few times,
 * and retries again when the window regains focus or the connection comes back.
 */
export function useRemittanceQueueAvailability(scope: string, enabled: boolean): boolean {
  const [available, setAvailable] = useState<{ key: string; value: boolean } | null>(null);
  const [attempt, setAttempt] = useState({ key: scope, count: 0 });
  const attemptCount = attempt.key === scope ? attempt.count : 0;

  useEffect(() => {
    if (!enabled) return;
    const controller = new AbortController();
    let retryTimer: number | undefined;
    const retry = (): void => setAttempt((current) => ({ key: scope, count: (current.key === scope ? current.count : 0) + 1 }));
    Promise.resolve()
      .then(() => remittanceQueueApi.availability(controller.signal))
      .then((response) => {
        if (!controller.signal.aborted) setAvailable({ key: scope, value: response.available === true });
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (!isTransientFailure(error)) {
          setAvailable({ key: scope, value: false });
          return;
        }
        const delay = RETRY_DELAYS_MS[attemptCount];
        if (delay !== undefined) retryTimer = window.setTimeout(retry, delay);
        window.addEventListener('focus', retry);
        window.addEventListener('online', retry);
      });
    return () => {
      controller.abort();
      window.clearTimeout(retryTimer);
      window.removeEventListener('focus', retry);
      window.removeEventListener('online', retry);
    };
  }, [enabled, scope, attemptCount]);

  return Boolean(enabled && available?.key === scope && available.value);
}
