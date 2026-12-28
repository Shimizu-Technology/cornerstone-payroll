export interface PaidHours { hours_worked?: number | string | null; overtime_hours?: number | string | null; holiday_hours?: number | string | null; pto_hours?: number | string | null }

type Hours = number | string | null | undefined;

// Rounded, so 335.8 + 0.1 + 0.1 is 336, not a hair more.
const total = (...values: Hours[]): number => Math.round(values.reduce<number>((sum, value) => sum + (Number(value) || 0), 0) * 10_000) / 10_000;
const shown = (hours: number): string => hours.toLocaleString('en-US', { maximumFractionDigits: 2 });
// Two weeks around the clock. A short final or correction payroll can still pay an earlier period's hours.
const LEAST_LIMIT = 14 * 24;
// A year of full-time work: unused PTO can be paid out in one check.
const PTO_LIMIT = 2080;

// Twelve hours on every day of the period is far past full time (84 a week),
// but people do work it. More than that asks the person to check, never refuses.
const HIGH_HOURS_PER_DAY = 12;

/** Days in the pay period, counting both ends; null when the dates are missing or backwards. */
function periodDays(startDate?: string | null, endDate?: string | null): number | null {
  const start = Date.parse(`${startDate?.slice(0, 10) ?? ''}T00:00:00Z`);
  const end = Date.parse(`${endDate?.slice(0, 10) ?? ''}T00:00:00Z`);
  const days = Math.round((end - start) / 86_400_000) + 1;
  return Number.isFinite(days) && days > 0 ? days : null;
}

function periodLimit(startDate?: string | null, endDate?: string | null): number {
  const days = periodDays(startDate, endDate);
  return days ? Math.max(LEAST_LIMIT, days * 24) : LEAST_LIMIT;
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

/**
 * Hours a person could work but rarely does: more than 12 a day across every
 * day of the period (84 in a week, 168 in two weeks, 12 on a one-day run).
 * Returns what is unusual about them, or null. Hours no higher than the
 * paycheck already has never ask again, and hours too many to pay get the
 * refusal from tooManyHoursMessage instead.
 */
export function highHoursMessage(hours: PaidHours, already: PaidHours | null, startDate?: string | null, endDate?: string | null): string | null {
  const days = periodDays(startDate, endDate);
  if (!days || tooManyHoursMessage(hours, already, startDate, endDate)) return null;
  const worked = total(hours.hours_worked, hours.overtime_hours, hours.holiday_hours);
  const workedBefore = total(already?.hours_worked, already?.overtime_hours, already?.holiday_hours);
  if (worked <= days * HIGH_HOURS_PER_DAY || worked <= workedBefore) return null;
  return `${shown(worked)} hours in ${days === 1 ? 'one day' : `${days} days`} is more than ${HIGH_HOURS_PER_DAY} hours a day.`;
}
