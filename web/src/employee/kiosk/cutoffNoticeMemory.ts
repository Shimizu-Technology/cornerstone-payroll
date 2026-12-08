import type { KioskCutoffNotice } from '../kiosk-api';

/** What this tablet has learned about a notice this session: seen, or no longer current. */
export type CutoffNoticeOutcome = 'acknowledged' | 'stale';
export type CutoffNoticeMemory = Readonly<Record<string, CutoffNoticeOutcome>>;

/** One notice, one stage, one worker session: a new worker or a moved cutoff starts clean. */
export function cutoffNoticeKey(sessionToken: string, notice: Pick<KioskCutoffNotice, 'notice_id' | 'stage'>): string {
  return `${sessionToken}:${notice.notice_id}:${notice.stage}`;
}

/** The memory after one outcome. Only the current session's entries are kept, so it never grows or leaks across workers. */
export function rememberCutoffNotice(
  memory: CutoffNoticeMemory,
  sessionToken: string,
  key: string,
  outcome: CutoffNoticeOutcome,
): CutoffNoticeMemory {
  const kept = Object.fromEntries(Object.entries(memory).filter(([existing]) => existing.startsWith(`${sessionToken}:`)));
  return { ...kept, [key]: outcome };
}
