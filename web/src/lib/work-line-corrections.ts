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

/** The server refused because the screen's version was behind: the rules or the work changed after it loaded. */
export function isConflict(error: unknown): boolean {
  return error instanceof ApiError && error.status === 409;
}

export const CONFLICT_HELP = 'We refreshed the list with the latest. Check it, then try again.';
