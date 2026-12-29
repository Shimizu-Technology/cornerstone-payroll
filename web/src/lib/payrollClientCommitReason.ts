import type { PayPeriod, PayrollReviewApproval } from '@/types';

/**
 * Is there an open change request on this review? The server decides
 * (PayrollReviewPackage#change_request_open?: asked, not taken back, and the
 * draft not already retired by the firm);
 * status "changes_requested" is the same answer from older payloads.
 */
export function hasOpenChangeRequest(review?: Pick<PayrollReviewApproval, 'change_request_open' | 'status'> | null): boolean {
  if (!review) return false;
  if (typeof review.change_request_open === 'boolean') return review.change_request_open;
  return review.status === 'changes_requested';
}

// Whose approval is done and whose is still awaited, in the firm's words
// (Dec 29 blind test: "Approve" also sends to the client).
export const FIRM_APPROVED_TEXT = 'Approved by your firm';
export const WAITING_FOR_CLIENT_TEXT = 'Waiting for the client to approve';
export const ASK_FIRM_ADMIN_TEXT = 'Did the client say yes by phone or email? You can’t record it yourself. Ask your firm admin.';
export function staffClientApprovalStatus(period: {
  status: PayPeriod['status'] | 'locked';
  client_payroll_approval_required?: boolean;
  payroll_review?: PayrollReviewApproval | null;
}): string | undefined {
  if (period.status !== 'approved' || !period.client_payroll_approval_required) return;
  const review = period.payroll_review;
  if (hasOpenChangeRequest(review)) return 'Client asked for changes';
  if (!review?.published_at) return 'Payroll hasn’t been sent to the client';
  if (review.status !== 'approved') return WAITING_FOR_CLIENT_TEXT;
  return review.approval_method === 'cornerstone_override' ? 'Your firm approved for the client' : 'Client approved';
}

export function clientApprovalRecordingGuidance(period: PayPeriod, supportSession: boolean): string | undefined {
  if (period.status !== 'approved' || !period.client_payroll_approval_required || hasOpenChangeRequest(period.payroll_review)) return;
  if (period.payroll_review?.status === 'approved' && period.payroll_review.published_at) return;

  if (!period.payroll_review?.published_at) return 'Roll back approval, then use “Approve and send to client” to send the payroll first.';
  if (supportSession) return 'Exit Sign in as first. Ask your firm admin to record the client’s yes if you don’t have access.';
  if (!period.can_record_client_approval && !period.can_override_client_approval) {
    return ASK_FIRM_ADMIN_TEXT;
  }
}

export function payrollClientCommitReason(period: Pick<PayPeriod, 'payroll_review' | 'client_payroll_approval_required'> & Partial<Pick<PayPeriod, 'status'>>): string | undefined {
  const review = period.payroll_review;
  if (review && hasOpenChangeRequest(review)) {
    return `${review.changes_requested_by_name || 'Client'} requested changes: ${(review.change_request_note ?? '').trim().replace(/\.+$/, '')}. Unapprove to make changes.`;
  }
  if (period.client_payroll_approval_required && (review?.status !== 'approved' || !review.published_at)) {
    if (period.status === 'approved' && review?.published_at) return `${WAITING_FOR_CLIENT_TEXT} before you can commit. ${FIRM_APPROVED_TEXT}.`;
    return 'Client approval is required for this revision before commit.';
  }
}
