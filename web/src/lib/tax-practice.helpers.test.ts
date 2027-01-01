// @vitest-environment jsdom

import { describe, expect, it } from 'vitest';
import {
  defaultTaxYear, guamDateTime, guamDueLabel, hasUnpaidBalance, isInReviewStage, isReadyForPickupStage,
  isWaitingForReviewer, keptListSearch, letterLine, rememberReturnOrigin, resolveWorkflowStage, returnOrigin, returnTitle, SCAN_STATUS_LABELS, shortReturnTitle, stageSlugFromName,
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

  it('identifies the review queue, pickup, and unpaid balances', () => {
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

  it('names a letter in one line, and says nothing for what it is about until somebody has', () => {
    expect(letterLine({ form_type: 'Proposed changes', notice_number: ' CP2000 ', agency_name: 'IRS', jurisdiction: 'federal' })).toBe('Letter CP2000 · IRS · Proposed changes');
    expect(letterLine({ form_type: 'Letter to read', notice_number: null, agency_name: null, jurisdiction: 'guam' })).toBe('Letter · Guam (DRT)');
    const unnamed = { tax_year: 2026, return_type: 'notice', form_type: 'Letter to read' };
    expect(shortReturnTitle(unnamed)).toBe('2026 Letter');
    expect(returnTitle(unnamed)).toBe('2026 Notice response');
  });

  it('goes back to Letters from a letter opened there, without opening the form again', () => {
    const scope = { user_id: 3, organization_id: 1 };
    rememberReturnOrigin(scope, '/tax/letters?client=5&new=1');
    expect(returnOrigin(scope)).toEqual({ path: '/tax/letters?client=5', label: 'Letters' });
    sessionStorage.clear();
  });

  it('never keeps a tax number somebody searched for', () => {
    expect(keptListSearch('?q=Mina+123-45-6789&stage=2&new=1')).toBe('?stage=2');
    expect(keptListSearch('q=12-3456789')).toBe('');
    expect(keptListSearch('?q=671-555-0142&page=2')).toBe('?q=671-555-0142&page=2');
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
