import { ApiError } from '@/services/api';

/** Shared by the reviewer's work-line corrections (p2.03 Work details, p2.05 Staff hours). */

export function createActionKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return `wd_${crypto.randomUUID()}`;
  return `wd_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
}

export function errorText(error: unknown, fallback: string): string {
  if (error instanceof ApiError) {
    const data = error.data as { error?: string } | undefined;
    return data?.error ?? error.message ?? fallback;
  }
  return error instanceof Error ? error.message : fallback;
}

/** The time is in a period a reviewer locked: nothing is stale, and reloading changes nothing. */
export function isPeriodLocked(error: unknown): boolean {
  return error instanceof ApiError && error.status === 409 && (error.data as { code?: string } | undefined)?.code === 'period_locked';
}

export const LOCKED_HELP = 'Someone allowed to lock time for this company can unlock the period in Shift review, then you can correct this.';

/** The server refused because the screen's version was behind: the rules or the work changed after it loaded. */
export function isConflict(error: unknown): boolean {
  return error instanceof ApiError && error.status === 409 && !isPeriodLocked(error);
}

export const CONFLICT_HELP = 'We refreshed the list with the latest. Check it, then try again.';

/** The server refused because the time is in a saved export and the reviewer hasn't confirmed correcting it (nothing was saved). */
export function isExportAcknowledgementRequired(error: unknown): boolean {
  return error instanceof ApiError && error.status === 422 && (error.data as { code?: string } | undefined)?.code === 'export_acknowledgement_required';
}

export const EXPORT_CONFIRM_LABEL = 'I understand this time is in a saved export. The export stays as it was and will be marked stale.';
export const EXPORT_CONFIRM_MISSING = 'Confirm that you are correcting time in a saved export.';
