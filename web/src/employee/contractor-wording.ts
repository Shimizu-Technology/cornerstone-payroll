import type { WorkerScheduleState } from './schedule-contracts';

/**
 * Server text written for employees ("your employer", "your manager"), said neutrally to a 1099
 * contractor (Dec 23 walkthrough): the company they contract with reviews their time.
 */
export function contractorWording(text: string): string {
  return text
    .replace(/\bYour (employer|manager)\b/g, 'The company')
    .replace(/\byour (employer|manager)\b/g, 'the company');
}

/** Whether the worker has any scheduled shift this week or coming up. */
export function hasScheduledShifts(data: WorkerScheduleState): boolean {
  return data.upcomingShifts.length > 0 || (data.mySchedule?.days.some((day) => day.shifts.length > 0) ?? false);
}
