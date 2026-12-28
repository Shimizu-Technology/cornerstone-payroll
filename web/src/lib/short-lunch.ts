/**
 * A completed unpaid lunch under 20 minutes, as the server flags it (Timekeeping::ShortLunch).
 * The server alone decides which lunches these are; screens only show them. Workers never get them.
 */
export interface TimekeepingShortLunch {
  break_id: string;
  shift_id: string;
  work_date: string;
  label: string;
  started_at: string;
  ended_at: string;
  /** The unpaid time the lunch still counts, in whole seconds. */
  duration_seconds: number;
}

function minutesWords(seconds: number): string {
  if (seconds < 60) return 'less than a minute';
  const minutes = Math.floor(seconds / 60);
  return minutes === 1 ? '1 minute' : `${minutes} minutes`;
}

/**
 * "Short lunch: 12 minutes. It's unpaid. If they kept working or it was just a quick break, mark it paid."
 * The last sentence is left out when this person can't mark it paid (their own shift, or a locked period).
 */
export function shortLunchNoteText(lunch: Pick<TimekeepingShortLunch, 'duration_seconds' | 'label'>, canMarkPaid = true): string {
  const name = lunch.label && lunch.label !== 'Lunch' ? `Short ${lunch.label.toLowerCase()}` : 'Short lunch';
  const fact = `${name}: ${minutesWords(lunch.duration_seconds)}. It's unpaid.`;
  return canMarkPaid ? `${fact} If they kept working or it was just a quick break, mark it paid.` : fact;
}
