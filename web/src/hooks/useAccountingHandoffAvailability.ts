import { useEffect, useState } from 'react';
import { accountingHandoffApi } from '@/services/accounting-handoff';

/**
 * True when the re-keying log is worth showing in the nav: a client the staff
 * member can reach has Register import turned on, or logged sessions already
 * exist to read.
 */
export function useAccountingHandoffAvailability(organizationId: number | null | undefined, enabled: boolean): boolean {
  const [available, setAvailable] = useState<{ key: string; value: boolean } | null>(null);
  const key = String(organizationId ?? '');

  useEffect(() => {
    if (!enabled) return;
    const controller = new AbortController();
    Promise.resolve()
      .then(() => accountingHandoffApi.availability(controller.signal))
      .then((response) => {
        if (!controller.signal.aborted) setAvailable({ key, value: response.available === true });
      })
      .catch(() => {
        if (!controller.signal.aborted) setAvailable({ key, value: false });
      });
    return () => controller.abort();
  }, [enabled, key]);

  return Boolean(enabled && available?.key === key && available.value);
}
