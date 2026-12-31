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

// Match CheckNumberIdentity on the server while keeping the stock's spelling in each field.
export function checkNumberIdentity(value: string): string {
  return value.trim().replace(/^0+(?=\d+$)/, '');
}

/** "22063–22066" for a run of numbers, "1100, 1102" for a few, or null when there are too many to name. */
function namedNumbers(numbers: string[]): string | null {
  const sorted = numbers.map((number) => number.trim()).sort((a, b) => Number(a) - Number(b));
  if (sorted.length > 1 && sorted.every((number, index) => Number(number) === Number(sorted[0]) + index)) {
    return `${sorted[0]}–${sorted.at(-1)}`;
  }
  return sorted.length <= 4 ? sorted.join(', ') : null;
}

export function putBackCheckNumbersLabel(numbers: string[]): string {
  if (numbers.every((number) => !number.trim())) return numbers.length === 1 ? 'Clear this number' : 'Clear these numbers';
  if (numbers.some((number) => !number.trim())) return 'Put back saved numbers';
  const named = namedNumbers(numbers);
  return named ? `Put back ${named}` : 'Put back saved numbers';
}

export function nextFreeNumbersLabel(numbers: string[]): string {
  const named = namedNumbers(numbers);
  return named ? `Use ${named}` : `Use the next free numbers, from ${numbers[0]}`;
}

/** Whose number was typed, and what to do now. A voided or replaced check's number is never offered again. */
export function checkNumberConflictHelp(
  conflict: { number: string; description: string; live: boolean },
  { canPutBack, canUseNext }: { canPutBack: boolean; canUseNext: boolean },
): string {
  const reason = conflict.live
    ? `Check #${conflict.number} is already used by ${conflict.description}.`
    : `Check #${conflict.number} can't be used again. It belongs to ${conflict.description}.`;
  const next = canUseNext ? 'use the next free numbers' : 'type a different number';
  return `${reason} ${canPutBack ? `Put back the saved numbers, or ${next}` : `${next[0].toUpperCase()}${next.slice(1)}`}.`;
}
