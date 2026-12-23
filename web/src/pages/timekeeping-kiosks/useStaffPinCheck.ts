import { useKiosksApi } from '@/components/timekeeping/useKiosksApi';
import { useCallback, useEffect, useRef, useState } from 'react';
import { ApiError } from '@/services/api';
import { staffPinProblemText } from './kiosk-admin';

export type StaffPinCheck =
  | { state: 'idle' }
  | { state: 'checking' }
  | { state: 'ok' }
  | { state: 'problem'; message: string };

const IDLE: StaffPinCheck = { state: 'idle' };
const CHECKING: StaffPinCheck = { state: 'checking' };

/** A fixed length, or the company's PIN-only range (shortest allowed to 8). */
export type StaffPinLength = number | { min: number; max: number };

function inRange(pin: string, digits: StaffPinLength): boolean {
  return typeof digits === 'number' ? pin.length === digits : pin.length >= digits.min && pin.length <= digits.max;
}

function pinKey(employeeId: string | null, pin: string, digits: StaffPinLength): string | null {
  return employeeId && inRange(pin, digits) ? `${employeeId}:${pin}` : null;
}

// With a range, every keystroke past the minimum is a whole PIN, so the check
// waits for a pause in typing instead of firing per digit.
const RANGE_CHECK_DELAY_MS = 400;

/**
 * Checks a staff-typed PIN once it has every digit, so the dialog can say why
 * it can't be used before Save. Pass a null employeeId to turn it off. A check
 * that fails to load allows Save, except a rate limit: the server checks again
 * on save, and `refuse` shows its reason.
 */
export function useStaffPinCheck(
  employeeId: string | null,
  pin: string,
  digits: StaffPinLength,
  /** Defaults to the page audience's check (`useKiosksApi()`), so client managers hit the client endpoint. */
  checkWorkerPin?: ReturnType<typeof useKiosksApi>['checkWorkerPin'],
): {
  check: StaffPinCheck;
  refuse: (refusedEmployeeId: string, refusedPin: string, message: string) => void;
} {
  const kiosksApi = useKiosksApi();
  const runCheck = checkWorkerPin ?? kiosksApi.checkWorkerPin;
  const key = pinKey(employeeId, pin, digits);
  const [result, setResult] = useState<{ key: string; check: StaffPinCheck } | null>(null);
  // Any change of input drops the old answer, so retyping the same PIN (after a
  // backspace, a choice change or reopening the dialog) waits for a fresh one.
  const [resultFor, setResultFor] = useState<string | null>(key);
  if (resultFor !== key) {
    setResultFor(key);
    setResult(null);
  }
  const currentKey = useRef(key);
  useEffect(() => { currentKey.current = key; }, [key]);

  useEffect(() => {
    if (!key || !employeeId) return undefined;
    let live = true;
    const run = () => { void runCheck(employeeId, pin).then((response) => {
      if (!live) return;
      setResult({
        key,
        check: response.available ? { state: 'ok' } : { state: 'problem', message: staffPinProblemText(response.code) ?? response.error },
      });
    }).catch((error: unknown) => {
      if (!live) return;
      setResult({ key, check: error instanceof ApiError && error.status === 429 ? { state: 'problem', message: error.message } : { state: 'ok' } });
    }); };
    // A fixed length checks at once; a range waits for a pause in typing.
    const timer = typeof digits === 'number' ? (run(), undefined) : setTimeout(run, RANGE_CHECK_DELAY_MS);
    return () => { live = false; if (timer !== undefined) clearTimeout(timer); };
    // The key already holds the employee and PIN.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, runCheck]);

  // A refusal only counts for the PIN still in the box; one for an earlier PIN is dropped.
  const refuse = useCallback((refusedEmployeeId: string, refusedPin: string, message: string) => {
    const refusedKey = pinKey(refusedEmployeeId, refusedPin, digits);
    if (refusedKey && refusedKey === currentKey.current) setResult({ key: refusedKey, check: { state: 'problem', message } });
  }, [digits]);

  const check = !key ? IDLE : result?.key === key ? result.check : CHECKING;
  return { check, refuse };
}
