import type { PayPeriod, PayrollReviewPackage } from '@/types';

/**
 * Is there an open change request on this review? The server decides
 * (PayrollReviewPackage#change_request_open?: asked, not taken back, and the
 * draft not already retired by the firm);
 * status "changes_requested" is the same answer from older payloads.
 */
export function hasOpenChangeRequest(review?: PayrollReviewPackage | null): boolean {
  if (!review) return false;
  if (typeof review.change_request_open === 'boolean') return review.change_request_open;
  return review.status === 'changes_requested';
}

// Whose approval is done and whose is still awaited, in the firm's words
// (Dec 29 blind test: "Approve" also sends to the client).
export const FIRM_APPROVED_TEXT = 'Approved by your firm';
export const WAITING_FOR_CLIENT_TEXT = 'Waiting for the client to approve';
// Only firm admins may record a client's yes (policy override_client_approval).
export const ADMIN_RECORDS_CLIENT_YES = 'If the client said yes by phone or email, a firm admin can record it on this page.';

export function payrollClientCommitReason(period: Pick<PayPeriod, 'payroll_review' | 'client_payroll_approval_required'> & Partial<Pick<PayPeriod, 'status'>>): string | undefined {
  const review = period.payroll_review;
  if (review && hasOpenChangeRequest(review)) {
    return `${review.changes_requested_by_name || 'Client'} requested changes: ${review.change_request_note}. Unapprove to make changes.`;
  }
  if (period.client_payroll_approval_required && (review?.status !== 'approved' || !review.published_at)) {
    if (period.status === 'approved' && review?.published_at) return `${FIRM_APPROVED_TEXT}. ${WAITING_FOR_CLIENT_TEXT} before you can commit.`;
    return 'Client approval is required for this revision before commit.';
  }
}
