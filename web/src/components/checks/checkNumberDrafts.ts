export function checkNumberValidationError(value: string, allowBlank = false) {
  const normalized = value.trim();
  if (!normalized && !allowBlank) return 'Enter a check number.';
  if (normalized && !/^\d+$/.test(normalized)) return 'Use numbers only.';
  if (normalized && Number(normalized) < 1) return 'Must be greater than 0.';
  if (normalized && Number(normalized) > 9_999_999) return 'Must be 9,999,999 or less.';
  return null;
}

/**
 * Numbers in order from a starting check number, keeping its width so leading
 * zeros on the paper stock survive (03127 → 03128, 03129, …).
 */
export function sequentialCheckNumbers(start: string, count: number): { numbers: string[] } | { error: string } {
  const normalized = start.trim();
  if (!/^\d+$/.test(normalized)) return { error: 'Enter the first check number using digits only, for example 03127.' };
  const first = Number(normalized);
  if (first < 1) return { error: 'The first check number must be greater than 0.' };
  if (first + count - 1 > 9_999_999) return { error: 'These numbers would go past 9,999,999. Start lower.' };
  return { numbers: Array.from({ length: count }, (_, index) => String(first + index).padStart(normalized.length, '0')) };
}

/** The number a "Check number 3129 is already used…" refusal names, if any. */
export function checkNumberNamedInError(message: string): string | null {
  return message.match(/check number #?(\d+)/i)?.[1] ?? null;
}
