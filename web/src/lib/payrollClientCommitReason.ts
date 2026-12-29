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

export function payrollClientCommitReason(period: Pick<PayPeriod, 'payroll_review' | 'client_payroll_approval_required'>): string | undefined {
  const review = period.payroll_review;
  if (review && hasOpenChangeRequest(review)) {
    return `${review.changes_requested_by_name || 'Client'} requested changes: ${(review.change_request_note ?? '').trim().replace(/\.+$/, '')}. Unapprove to make changes.`;
  }
  if (period.client_payroll_approval_required && (review?.status !== 'approved' || !review.published_at)) {
    return 'Client approval is required for this revision before commit.';
  }
}
