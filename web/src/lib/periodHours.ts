/**
 * Catches a slip of the finger, like 80 typed as 9080: more worked hours than
 * the pay period has hours in it. Returns the message to show, or null.
 */
export function tooManyHoursMessage(hours: number, startDate?: string | null, endDate?: string | null): string | null {
  const start = Date.parse(`${startDate ?? ''}T00:00:00Z`);
  const end = Date.parse(`${endDate ?? ''}T00:00:00Z`);
  if (!Number.isFinite(start) || !Number.isFinite(end) || end < start) return null;
  const available = (Math.round((end - start) / 86_400_000) + 1) * 24;
  return hours > available
    ? `${hours.toLocaleString('en-US', { maximumFractionDigits: 2 })} hours is more than this pay period has (${available}). Check the regular and overtime hours.`
    : null;
}
