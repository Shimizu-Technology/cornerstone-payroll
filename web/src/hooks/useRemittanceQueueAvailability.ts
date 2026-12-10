import { useEffect, useState } from 'react';
import { remittanceQueueApi } from '@/services/remittance-queue';

/**
 * True when the withheld-money queue has something for this staff member to see,
 * the same check the Inbox uses before showing its "Withheld money" link.
 */
export function useRemittanceQueueAvailability(scope: string, enabled: boolean): boolean {
  const [available, setAvailable] = useState<{ key: string; value: boolean } | null>(null);

  useEffect(() => {
    if (!enabled) return;
    const controller = new AbortController();
    Promise.resolve()
      .then(() => remittanceQueueApi.availability(controller.signal))
      .then((response) => {
        if (!controller.signal.aborted) setAvailable({ key: scope, value: response.available === true });
      })
      .catch(() => {
        if (!controller.signal.aborted) setAvailable({ key: scope, value: false });
      });
    return () => controller.abort();
  }, [enabled, scope]);

  return Boolean(enabled && available?.key === scope && available.value);
}
