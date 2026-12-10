import { useCallback, useEffect, useState } from 'react';
import { timekeepingKiosksApi } from '@/services/timekeeping-kiosks';
import { staffPinProblemText } from './kiosk-admin';

export type StaffPinCheck =
  | { state: 'idle' }
  | { state: 'checking' }
  | { state: 'ok' }
  | { state: 'problem'; message: string };

const IDLE: StaffPinCheck = { state: 'idle' };
const CHECKING: StaffPinCheck = { state: 'checking' };

/**
 * Checks a staff-typed PIN once it has every digit, so the dialog can say why
 * it can't be used before Save. Pass a null employeeId to turn it off. A check
 * that fails to load allows Save: the server checks again on save, and
 * `refuse` shows its reason.
 */
export function useStaffPinCheck(employeeId: string | null, pin: string, digits: number): {
  check: StaffPinCheck;
  refuse: (message: string) => void;
} {
  const key = employeeId && pin.length === digits ? `${employeeId}:${pin}` : null;
  const [result, setResult] = useState<{ key: string; check: StaffPinCheck } | null>(null);

  useEffect(() => {
    if (!key || !employeeId) return undefined;
    let live = true;
    timekeepingKiosksApi.checkWorkerPin(employeeId, pin).then((response) => {
      if (!live) return;
      setResult({
        key,
        check: response.available ? { state: 'ok' } : { state: 'problem', message: staffPinProblemText(response.code) ?? response.error },
      });
    }).catch(() => {
      if (live) setResult({ key, check: { state: 'ok' } });
    });
    return () => { live = false; };
    // The key already holds the employee and PIN.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);

  const refuse = useCallback((message: string) => {
    if (key) setResult({ key, check: { state: 'problem', message } });
  }, [key]);

  const check = !key ? IDLE : result?.key === key ? result.check : CHECKING;
  return { check, refuse };
}
