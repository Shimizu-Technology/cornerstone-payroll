import { ApiError } from '@/services/api';
import { errorCode, validationMessage } from '@/lib/tax-practice';
import type { IntakeReviewOutcome, IntakeSubmissionSource, IntakeSubmissionStatus } from '@/services/tax-intake-review';

export const TAX_INTAKE_PATH = '/tax/intake';
export const taxIntakeSubmissionPath = (id: string) => `${TAX_INTAKE_PATH}/${encodeURIComponent(id)}`;

/** The queue's views, in chip order: what still needs a decision first. */
export const INTAKE_STATUSES: IntakeSubmissionStatus[] = ['pending_review', 'approved_new', 'merged', 'kept_separate', 'rejected'];

export const INTAKE_STATUS_LABELS: Record<IntakeSubmissionStatus, string> = {
  pending_review: 'Waiting for review',
  approved_new: 'Added as new client',
  merged: 'Merged',
  kept_separate: 'Kept separate',
  rejected: 'Rejected',
};

export const INTAKE_SOURCE_LABELS: Record<IntakeSubmissionSource, string> = {
  public_intake: 'Website',
  kiosk: 'Front desk',
};

/** What each review did, said after it succeeds. */
export const INTAKE_OUTCOME_DONE: Record<IntakeReviewOutcome, string> = {
  approve_new: 'Added as a new client with a return for that tax year.',
  merge: 'Merged into the existing client.',
  keep_separate: 'Kept separate: a new client was added alongside the one with the same email.',
  reject: 'Rejected. No client was added.',
};

export const intakeName = (item: { first_name: string | null; last_name: string | null }): string =>
  [item.first_name, item.last_name].filter(Boolean).join(' ') || 'No name given';

/** A refused review, in plain English. */
export function intakeReviewProblem(error: unknown, fallback = 'The review couldn’t be saved.'): string {
  switch (errorCode(error)) {
    case 'tax_intake_already_reviewed':
      return 'Someone already reviewed this submission. The page now shows what they decided.';
    case 'tax_intake_merge_target_invalid':
      return 'Merge only into an active individual client. Choose another client, or add this person as a new client.';
    case 'tax_intake_review_invalid':
      return `${validationMessage(error, 'Some answers can’t be saved on a client as they are.')} Nothing was changed. Add the person as a new client by hand, or reject this submission.`;
    case 'tax_audit_unavailable':
      return 'The review couldn’t be recorded in the audit log, so nothing was changed. Try again shortly.';
    default:
      break;
  }
  if (error instanceof ApiError && error.status === 404) return 'That submission or client isn’t in your practice any more. Go back to the queue.';
  return `${validationMessage(error, fallback)} Nothing was changed.`;
}
