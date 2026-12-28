import type { PayRunPurpose } from '@/types';

/**
 * Runs that pay a one-time amount rather than hours worked. Their pay period
 * may be a single day; the server (PayPeriod#single_day_allowed?) has the
 * same list.
 */
export const SINGLE_DAY_RUN_PURPOSES: readonly PayRunPurpose[] = ['bonus', 'commission', 'off_cycle_tips'];

export function allowsSingleDay(purpose: PayRunPurpose): boolean {
  return SINGLE_DAY_RUN_PURPOSES.includes(purpose);
}

/**
 * What's wrong with a pay period's start and end, or null. A correction run
 * follows the run it corrects, which only the server knows, so a one-day
 * correction is left to the server.
 */
export function payRunDateError(purpose: PayRunPurpose, startDate: string, endDate: string, followsCorrectedRun = false): string | null {
  if (!startDate || !endDate) return null;
  if (endDate < startDate) return 'End date must be on or after the start date.';
  if (endDate === startDate && !allowsSingleDay(purpose) && !followsCorrectedRun && purpose !== 'correction') {
    return 'End date must be after the start date. Only a bonus, commission or off-cycle tips run can be a single day.';
  }
  return null;
}
