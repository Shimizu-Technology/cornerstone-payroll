import { sentenceStart } from '@/lib/firmName';
import type { FormsAudience, FormsTrackerRow } from '@/services/onboarding-forms-api';

const W4_NEEDS_ACTION = new Set(['missing', 'missing_no_paper_found', 'missing_exempt_expired', 'exempt_renew', 'keyed_scan_missing', 'on_file_elsewhere']);

/** The tracker's line for a signed W-4 or W-9 the firm is checking, for a client. */
export function firmCheckingLine(firm: string): string {
  return `${sentenceStart(firm)} is checking this. Nothing for you to do.`;
}

/**
 * Whose turn it is on a tracker row (a signed W-4 or W-9 waiting for review, or any W-4 row), from the row's real state and what the person
 * looking can do. In order: a signed form waiting for review, an IRS letter, where the latest W-4 request stands (the server's w4_turn:
 * still sending, didn't reach them, or with the worker as a link or in the app), then the W-4's own status. Empty for a W-4 that's done.
 */
export function w4TurnLine(row: FormsTrackerRow, { audience, firm, canReview, canAct, canSend, done = false }: {
  audience: FormsAudience; firm: string; canReview: boolean; canAct: boolean;
  /** Can send this person a W-4 request (canAct can also mean only entering a paper W-4). */
  canSend: boolean;
  /** A good W-4 is on file and no new one is needed, so the row has no Send button. */
  done?: boolean;
}): string | null {
  // A signed form waiting for review, W-4 or W-9: whoever can review has it.
  if (row.review_id) {
    if (canReview) return `Your turn: check the signed ${row.form === 'w4' ? 'W-4' : 'W-9'} and apply it.`;
    return audience === 'client' ? firmCheckingLine(firm) : 'Waiting for a reviewer. Nothing for you to do.';
  }
  if (row.form !== 'w4') return null;
  // An IRS letter wins over any older request still open.
  if (row.status === 'set_by_agency') return 'Nothing for you to do. An IRS letter set this withholding.';
  // The sender's turn: the request didn't reach them. Someone who can't send hears who will.
  const fix = (problem: string, step: string): string | null => {
    if (done) return null;
    // The row says why it can't be sent right now ("Add email first"): that's the next step.
    if (canSend) return row.send_block ? problem : `${problem} ${sentenceStart(step)}.`;
    return audience === 'client' ? `${problem} ${sentenceStart(firm)} will ${step}.` : `${problem} Ask someone at your firm who sends these to ${step}.`;
  };
  switch (row.w4_turn) {
    case 'sending': return 'Sending the W-4 link now.';
    case 'not_delivered': return fix('The email didn’t reach them.', 'fix the address and send it again');
    case 'not_emailed': return fix('The W-4 email wasn’t sent.', 'send it again');
    case 'not_confirmed': return fix('We can’t tell if the W-4 email reached them.', 'send it again if they don’t have it');
    case 'link': return 'Their turn: they have the W-4 link.';
    case 'app': return 'Their turn: it’s waiting in their employee app.';
    case 'app_not_signed_up': return 'Their turn: it’s waiting in their employee app. They haven’t signed up yet.';
    default: break;
  }
  if (!W4_NEEDS_ACTION.has(row.status) && !row.redo_needed) return null;
  if (canAct) return 'Your turn.';
  return audience === 'client' ? `${sentenceStart(firm)} handles this. Nothing for you to do.` : null;
}
