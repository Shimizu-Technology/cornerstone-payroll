import { sentenceStart } from '@/lib/firmName';
import type { FormsAudience, FormsTrackerRow } from '@/services/onboarding-forms-api';

const W4_NEEDS_ACTION = new Set(['missing', 'missing_no_paper_found', 'missing_exempt_expired', 'exempt_renew', 'keyed_scan_missing', 'on_file_elsewhere']);

/**
 * Whose turn it is on a tracker row (a signed W-4 or W-9 waiting for review, or any W-4 row), from the row's real state and what the person
 * looking can do: the worker (an open link), whoever reviews signed W-4s, or the
 * person reading. Empty for a W-4 that's done.
 */
export function w4TurnLine(row: FormsTrackerRow, { audience, firm, canReview, canAct }: {
  audience: FormsAudience; firm: string; canReview: boolean; canAct: boolean;
}): string | null {
  // A signed form waiting for review, W-4 or W-9: whoever can review has it.
  if (row.review_id) {
    if (canReview) return `Your turn: check the signed ${row.form === 'w4' ? 'W-4' : 'W-9'} and apply it.`;
    return audience === 'client'
      ? `${sentenceStart(firm)} is checking this. Nothing for you to do.`
      : 'Waiting for a reviewer. Nothing for you to do.';
  }
  if (row.form !== 'w4') return null;
  if (row.awaiting_worker) return 'Their turn: they have the W-4 link.';
  if (row.status === 'set_by_agency') return 'Nothing for you to do. An IRS letter set this withholding.';
  if (!W4_NEEDS_ACTION.has(row.status) && !row.redo_needed) return null;
  if (canAct) return 'Your turn.';
  return audience === 'client' ? `${sentenceStart(firm)} handles this. Nothing for you to do.` : null;
}
