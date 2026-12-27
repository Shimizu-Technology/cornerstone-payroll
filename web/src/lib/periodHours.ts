export interface PaidHours { hours_worked?: number | string | null; overtime_hours?: number | string | null; holiday_hours?: number | string | null; pto_hours?: number | string | null }

type Hours = number | string | null | undefined;

// Rounded, so 335.8 + 0.1 + 0.1 is 336, not a hair more.
const total = (...values: Hours[]): number => Math.round(values.reduce<number>((sum, value) => sum + (Number(value) || 0), 0) * 10_000) / 10_000;
const shown = (hours: number): string => hours.toLocaleString('en-US', { maximumFractionDigits: 2 });
// Two weeks around the clock. A short final or correction payroll can still pay an earlier period's hours.
const LEAST_LIMIT = 14 * 24;
// A year of full-time work: unused PTO can be paid out in one check.
const PTO_LIMIT = 2080;

function periodLimit(startDate?: string | null, endDate?: string | null): number {
  const start = Date.parse(`${startDate?.slice(0, 10) ?? ''}T00:00:00Z`);
  const end = Date.parse(`${endDate?.slice(0, 10) ?? ''}T00:00:00Z`);
  const hours = (Math.round((end - start) / 86_400_000) + 1) * 24;
  return Number.isFinite(hours) ? Math.max(LEAST_LIMIT, hours) : LEAST_LIMIT;
}

/** A paycheck's hours added up across its earning entries. */
export function hoursAcrossEntries(entries: { regular_hours?: Hours; overtime_hours?: Hours; holiday_hours?: Hours; pto_hours?: Hours }[]): PaidHours {
  return {
    hours_worked: total(...entries.map(entry => entry.regular_hours)), overtime_hours: total(...entries.map(entry => entry.overtime_hours)),
    holiday_hours: total(...entries.map(entry => entry.holiday_hours)), pto_hours: total(...entries.map(entry => entry.pto_hours)),
  };
}

/**
 * Catches a slip of the finger, like 80 typed as 9080: more hours than one
 * paycheck could hold. Returns the message to show, or null. Hours no higher
 * than the paycheck already has are never refused, so its other amounts can
 * still be corrected.
 */
export function tooManyHoursMessage(hours: PaidHours, already: PaidHours | null, startDate?: string | null, endDate?: string | null): string | null {
  const worked = total(hours.hours_worked, hours.overtime_hours, hours.holiday_hours);
  const workedBefore = total(already?.hours_worked, already?.overtime_hours, already?.holiday_hours);
  if (worked > periodLimit(startDate, endDate) && worked > workedBefore) {
    return `${shown(worked)} hours is too many for one paycheck. Check the regular, overtime and holiday hours.`;
  }
  const pto = total(hours.pto_hours);
  if (pto > PTO_LIMIT && pto > total(already?.pto_hours)) return `${shown(pto)} PTO hours is too many for one paycheck. Check the PTO hours.`;
  return null;
}
