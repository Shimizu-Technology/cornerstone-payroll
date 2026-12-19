import { useEffect, useState } from 'react';
import { w2cCorrectionsApi } from '@/services/w2c-corrections';

/**
 * True when the selected client can use the W-2c workspace: the corrected
 * filings switch is on, or recorded batches exist to view read-only.
 */
export function useW2cCorrectionsAvailability(companyId: number | null, enabled: boolean): boolean {
  const [available, setAvailable] = useState<{ companyId: number; value: boolean } | null>(null);

  useEffect(() => {
    if (!enabled || !companyId) return;
    const controller = new AbortController();
    Promise.resolve()
      .then(() => w2cCorrectionsApi.list(companyId, controller.signal))
      .then((response) => setAvailable({ companyId, value: response.meta.switch_on || response.meta.batch_count > 0 }))
      .catch(() => setAvailable({ companyId, value: false }));
    return () => controller.abort();
  }, [companyId, enabled]);

  return Boolean(enabled && companyId && available?.companyId === companyId && available.value);
}
