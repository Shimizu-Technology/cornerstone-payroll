import { describe, expect, it } from 'vitest';
import { hasOpenChangeRequest, payrollClientCommitReason, staffClientApprovalStatus } from './payrollClientCommitReason';
import type { PayrollReviewPackage } from '@/types';

const review = { id: 1, revision: 1, schema_version: 'v1', calculation_checksum: 'a', checksum_short: 'a', generated_at: '2026-11-17T00:00:00Z',
  acknowledgement: 'I approve.', published_at: '2026-11-17T00:00:00Z' } as PayrollReviewPackage;

describe('payrollClientCommitReason', () => {
  it('blocks commit on an open change request', () => {
    const asked = { ...review, status: 'changes_requested' as const, change_request_open: true, changes_requested_by_name: 'Pat', change_request_note: 'Add hours' };
    expect(hasOpenChangeRequest(asked)).toBe(true);
    expect(payrollClientCommitReason({ payroll_review: asked, client_payroll_approval_required: true })).toBe('Pat requested changes: Add hours. Unapprove to make changes.');
  });

  it('treats a taken-back request as closed, but still needs the client to approve', () => {
    const takenBack = { ...review, status: 'pending' as const, change_request_open: false, change_request_note: 'Add hours', changes_requested_at: '2026-11-17T01:00:00Z' };
    expect(hasOpenChangeRequest(takenBack)).toBe(false);
    expect(payrollClientCommitReason({ payroll_review: takenBack, client_payroll_approval_required: true })).toBe('Client approval is required for this revision before commit.');
    expect(payrollClientCommitReason({ payroll_review: { ...takenBack, status: 'approved' }, client_payroll_approval_required: true })).toBeUndefined();
  });

  it('says the firm approved and the client is awaited once the payroll was sent', () => {
    const sent = { ...review, status: 'pending' as const };
    expect(payrollClientCommitReason({ status: 'approved', payroll_review: sent, client_payroll_approval_required: true }))
      .toBe('Waiting for the client to approve before you can commit. Approved by your firm.');
    expect(payrollClientCommitReason({ status: 'approved', payroll_review: { ...sent, published_at: undefined }, client_payroll_approval_required: true }))
      .toBe('Client approval is required for this revision before commit.');
    expect(payrollClientCommitReason({ status: 'approved', payroll_review: sent, client_payroll_approval_required: false })).toBeUndefined();
  });

  it('takes the server’s answer, so a row the firm retired with a request on it is not open', () => {
    const retired = { ...review, status: 'superseded' as const, change_request_open: false, change_request_note: 'Add hours', changes_requested_at: '2026-11-17T01:00:00Z' };
    expect(hasOpenChangeRequest(retired)).toBe(false);
    expect(hasOpenChangeRequest({ ...retired, change_request_open: undefined, status: 'changes_requested' as const })).toBe(true);
    expect(hasOpenChangeRequest({ ...retired, change_request_open: undefined })).toBe(false);
  });
});

it('ends the quoted request with one full stop', () => {
  const review = { id: 1, status: 'changes_requested', changes_requested_by_name: 'Pat', change_request_note: 'Add hours. ' } as unknown as PayrollReviewPackage;
  expect(payrollClientCommitReason({ payroll_review: review, client_payroll_approval_required: true })).toBe('Pat requested changes: Add hours. Unapprove to make changes.');
});

it('shows the client decision from the current review without treating a firm override as a client answer', () => {
  const approved = { status: 'approved', client_payroll_approval_required: true } as const;
  expect(staffClientApprovalStatus({ ...approved, payroll_review: { ...review, status: 'changes_requested' } })).toBe('Client asked for changes');
  expect(staffClientApprovalStatus({ ...approved, payroll_review: { ...review, status: 'pending', change_request_open: false } })).toBe('Waiting for the client to approve');
  expect(staffClientApprovalStatus({ ...approved, payroll_review: { ...review, status: 'approved' } })).toBe('Client approved');
  expect(staffClientApprovalStatus({ ...approved, payroll_review: { ...review, status: 'approved', approval_method: 'cornerstone_override' } })).toBe('Your firm approved for the client');
  expect(staffClientApprovalStatus({ ...approved, payroll_review: null })).toBe('Payroll hasn’t been sent to the client');
  expect(staffClientApprovalStatus({ ...approved, client_payroll_approval_required: false })).toBeUndefined();
});
