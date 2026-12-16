import type { NextCheckNumberAdvanceConfirmation } from '@/types';

/** A save that would move the client's next check number forward. */
export interface NextCheckNumberAdvance {
  current: number;
  proposed: number;
}

/** A save confirmed against a next check number that someone else has since changed. Nothing was saved. */
export interface NextCheckNumberChanged {
  current: number;
  message: string;
}

/** The highest check number; the next check number stops here, as on the server. */
export const MAX_CHECK_NUMBER = 9_999_999;

const CONFIRMATION_REQUIRED = 'next_check_number_advance_confirmation_required';
const CHANGED = 'next_check_number_changed';

/**
 * The next check number saving these numbers moves the counter to, or null
 * when none reaches it. Numbers compare by value, as the server does:
 * leading zeros don't count (05001 is 5001), anything not all digits is
 * ignored, and the counter never goes past MAX_CHECK_NUMBER.
 */
export function proposedNextCheckNumber(numbers: readonly string[], current: number | null | undefined): number | null {
  if (current == null) return null;
  const values = numbers.map((number) => number.trim()).filter((number) => /^\d+$/.test(number)).map(Number);
  if (values.length === 0) return null;
  const proposed = Math.min(Math.max(...values) + 1, MAX_CHECK_NUMBER);
  return proposed > current ? proposed : null;
}

/** What a confirmed save sends: the exact change, from the counter it was confirmed against. */
export function advanceConfirmation(advance: NextCheckNumberAdvance): NextCheckNumberAdvanceConfirmation {
  return {
    confirm_next_check_number_advance: true,
    expected_next_check_number: advance.current,
    confirmed_next_check_number: advance.proposed,
  };
}

/**
 * The server's fresh numbers when it asks to confirm a counter change (an
 * ApiError with status 409 and its code), else null.
 */
export function nextCheckNumberAdvanceFromError(err: unknown): NextCheckNumberAdvance | null {
  if (typeof err !== 'object' || err === null) return null;
  const { status, data } = err as { status?: unknown; data?: Record<string, unknown> | null };
  if (status !== 409 || data?.code !== CONFIRMATION_REQUIRED) return null;
  const current = Number(data.current_next_check_number);
  const proposed = Number(data.proposed_next_check_number);
  return Number.isInteger(current) && Number.isInteger(proposed) ? { current, proposed } : null;
}

/**
 * The server's answer when a confirmed save was made against a next check
 * number that someone else has since moved (HTTP 409), else null.
 */
export function nextCheckNumberChangedFromError(err: unknown): NextCheckNumberChanged | null {
  if (typeof err !== 'object' || err === null) return null;
  const { status, data, message } = err as { status?: unknown; data?: Record<string, unknown> | null; message?: unknown };
  if (status !== 409 || data?.code !== CHANGED) return null;
  const current = Number(data.current_next_check_number);
  if (!Number.isInteger(current)) return null;
  const text = typeof data.error === 'string' && data.error.trim() ? data.error : typeof message === 'string' ? message : '';
  return { current, message: text || `This client's next check number changed to ${current} before you confirmed. Your check numbers were not saved.` };
}
