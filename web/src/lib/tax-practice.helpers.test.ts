// @vitest-environment jsdom

import { describe, expect, it } from 'vitest';
import {
  defaultTaxYear, guamDateTime, guamDueLabel, hasUnpaidBalance, isInReviewStage, isReadyForPickupStage, isReturnDueWithinDays, isReturnLate,
  isWaitingForReviewer, resolveWorkflowStage, SCAN_STATUS_LABELS, stageSlugFromName,
} from './tax-practice';

describe('Tax Practice plain-words & status helpers', () => {
  it('omits ChST from formatted due dates and timestamps and uses virus check wording', () => {
    expect(guamDueLabel('2027-04-15')).toBe('Apr 15, 2027');
    expect(guamDueLabel(null)).toBe('No due date');
    expect(guamDateTime('2026-12-08T00:15:00Z')).toBe('Dec 8, 2026, 10:15 AM');
    expect(guamDateTime('2026-12-08T00:15:00Z')).not.toContain('ChST');
    for (const info of Object.values(SCAN_STATUS_LABELS)) {
      expect(info.detail.toLowerCase()).not.toContain('malware');
      expect(info.detail.toLowerCase()).toContain('virus check');
    }
  });

  it('identifies late returns, returns due within 7 days, review queue, and unpaid balances', () => {
    const today = '2026-12-11';
    expect(isReturnLate({ due_on: '2026-12-10', stage: { is_terminal: false } }, today)).toBe(true);
    expect(isReturnLate({ due_on: '2026-12-11', stage: { is_terminal: false } }, today)).toBe(false);
    expect(isReturnLate({ due_on: '2026-12-01', stage: { is_terminal: true } }, today)).toBe(false);

    expect(isReturnDueWithinDays({ due_on: '2026-12-11', stage: { is_terminal: false } }, 7, today)).toBe(true);
    expect(isReturnDueWithinDays({ due_on: '2026-12-18', stage: { is_terminal: false } }, 7, today)).toBe(true);
    expect(isReturnDueWithinDays({ due_on: '2026-12-19', stage: { is_terminal: false } }, 7, today)).toBe(false);
    expect(isReturnDueWithinDays({ due_on: '2026-12-10', stage: { is_terminal: false } }, 7, today)).toBe(false);

    expect(isInReviewStage({ name: 'In Review' })).toBe(true);
    expect(isInReviewStage({ slug: 'in_review', name: 'Manager Check' })).toBe(true);
    expect(isReadyForPickupStage({ portal_action_kind: 'ready_for_pickup', name: 'Pickup' })).toBe(true);

    expect(isWaitingForReviewer({ stage: { slug: 'in_review', is_terminal: false }, reviewed_by: { id: 7 } }, 7)).toBe(true);
    expect(isWaitingForReviewer({ stage: { slug: 'in_review', is_terminal: false }, reviewed_by: { id: 8 } }, 7)).toBe(false);
    expect(isWaitingForReviewer({ stage: { slug: 'in_preparation', is_terminal: false }, reviewed_by: { id: 7 } }, 7)).toBe(false);

    const renamedStages = new Map([
      [2, { id: 2, name: 'Manager Check', slug: 'manager_check', platform_default_key: 'in_review', is_terminal: false }],
    ]);
    const refWithoutKey = { id: 2, name: 'Manager Check', slug: 'manager_check', is_terminal: false };
    expect(isInReviewStage(resolveWorkflowStage(refWithoutKey, renamedStages))).toBe(true);
    expect(isWaitingForReviewer({ stage: refWithoutKey, reviewed_by: { id: 7 } }, 7, renamedStages)).toBe(true);

    expect(hasUnpaidBalance({ balance_due_cents: 1500, payment_status: 'unpaid' })).toBe(true);
    expect(hasUnpaidBalance({ balance_due_cents: 0, payment_status: 'paid' })).toBe(false);
    expect(hasUnpaidBalance({ balance_due_cents: 1500, payment_status: 'waived' })).toBe(false);
  });

  it('auto-generates valid internal stage slugs from plain-English names', () => {
    expect(stageSlugFromName('Waiting on Client')).toBe('waiting_on_client');
    expect(stageSlugFromName('2026 Review!')).toBe('stage_2026_review');
    expect(stageSlugFromName('   ')).toBe('stage_custom');
  });
});

describe('defaultTaxYear', () => {
  it('defaults to last year from January through April and this year from May', () => {
    expect(defaultTaxYear('2027-01-02')).toBe('2026');
    expect(defaultTaxYear('2027-04-30')).toBe('2026');
    expect(defaultTaxYear('2027-05-01')).toBe('2027');
    expect(defaultTaxYear('2026-12-11')).toBe('2026');
  });
});
