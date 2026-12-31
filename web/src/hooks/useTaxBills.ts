import { useCallback, useEffect, useRef, useState } from 'react';
import { taxPracticeApi, type TaxBill } from '@/services/tax-practice';

export interface TaxBillsState {
  bills?: TaxBill[];
  truncated: boolean;
  failed: boolean;
  reload: () => Promise<void>;
}

/** The practice's tax bills, for someone with both Tax access and firm billing. Nothing is requested for anyone else. */
export function useTaxBills(enabled: boolean): TaxBillsState {
  const [state, setState] = useState<{ bills?: TaxBill[]; truncated: boolean; failed: boolean }>({ truncated: false, failed: false });
  const latest = useRef(0);
  const reload = useCallback(async () => {
    if (!enabled) return;
    const request = ++latest.current;
    try {
      const { bills, truncated } = await taxPracticeApi.listBills();
      if (latest.current === request) setState({ bills, truncated, failed: false });
    } catch {
      if (latest.current === request) setState((current) => ({ ...current, failed: true }));
    }
  }, [enabled]);
  useEffect(() => {
    setState({ truncated: false, failed: false });
    void reload();
    return () => { latest.current += 1; };
  }, [reload]);
  return { ...state, reload };
}
