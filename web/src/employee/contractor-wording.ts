import type { WorkerScheduleState } from './schedule-contracts';

/**
 * Text written for employees ("your employer", "your manager"), said neutrally to a 1099
 * contractor (Dec 23 walkthrough; round 1, I2 and I4): the company they contract with reviews
 * their time. Contractors have no manager, so no sentence they read names one.
 */
export function contractorWording(text: string): string {
  return text
    .replace(/\bYour manager or office\b/g, 'The company')
    .replace(/\byour manager or office\b/g, 'the company')
    .replace(/\bYour (employer|manager)\b/g, 'The company')
    .replace(/\byour (employer|manager)\b/g, 'the company')
    .replace(/\bmy manager and I\b/g, 'the company and I')
    .replace(/\bWaiting for manager\b/g, 'Waiting for the company')
    .replace(/\bManager's name\b/g, 'Name of who agreed');
}

/** Whether the worker has any scheduled shift this week or coming up. */
export function hasScheduledShifts(data: WorkerScheduleState): boolean {
  return data.upcomingShifts.length > 0 || (data.mySchedule?.days.some((day) => day.shifts.length > 0) ?? false);
}
