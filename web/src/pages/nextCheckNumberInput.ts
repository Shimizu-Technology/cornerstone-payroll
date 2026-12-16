import { MAX_CHECK_NUMBER } from '@/components/checks/nextCheckNumberAdvance';

/**
 * What is wrong with a typed next check number, in plain words, or null when
 * it is a whole number from 1 to 9,999,999. Nothing is rounded or guessed:
 * "1041.5", "-3" and "1041abc" are refused, not turned into another number.
 */
export function nextCheckNumberInputError(text: string): string | null {
  const value = text.trim();
  if (!value) return 'Enter the next check number.';
  if (/^-/.test(value)) return 'The next check number must be greater than 0.';
  if (/[.,]/.test(value) && /^[\d.,]+$/.test(value)) return 'Use a whole number for the next check number, like 1041, with no decimals.';
  if (!/^\d+$/.test(value)) return 'Use digits only for the next check number, like 1041, with no letters or symbols.';
  if (Number(value) < 1) return 'The next check number must be greater than 0.';
  if (Number(value) > MAX_CHECK_NUMBER) return 'The next check number cannot be more than 9,999,999.';
  return null;
}
