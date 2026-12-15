import type { NextCheckNumberAdvanceConfirmation } from '@/types';

/** A save that would move the client's next check number forward. */
export interface NextCheckNumberAdvance {
  current: number;
  proposed: number;
}

const CONFIRMATION_REQUIRED = 'next_check_number_advance_confirmation_required';

/**
 * The next check number saving these numbers moves the counter to, or null
 * when none reaches it. Numbers compare by value, as the server does:
 * leading zeros don't count (05001 is 5001), and anything not all digits is ignored.
 */
export function proposedNextCheckNumber(numbers: readonly string[], current: number | null | undefined): number | null {
  if (current == null) return null;
  const values = numbers.map((number) => number.trim()).filter((number) => /^\d+$/.test(number)).map(Number);
  if (values.length === 0) return null;
  const proposed = Math.max(...values) + 1;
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
