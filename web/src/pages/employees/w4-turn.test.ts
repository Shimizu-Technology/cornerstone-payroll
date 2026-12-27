import { describe, expect, it } from 'vitest';
import type { FormsTrackerRow } from '@/services/onboarding-forms-api';
import { w4TurnLine } from './w4-turn';

const row = (overrides: Partial<FormsTrackerRow>): FormsTrackerRow => ({
  employee_id: 1, name: 'Avery Synthetic', form: 'w4', status: 'missing', status_label: 'Missing', ...overrides,
} as FormsTrackerRow);
const client = { audience: 'client' as const, firm: 'Tasa Bookkeeping', canReview: false, canAct: true };
const staff = { audience: 'admin' as const, firm: 'Tasa Bookkeeping', canReview: true, canAct: true };

describe('w4TurnLine', () => {
  it('says the firm has a signed W-4 when the client can’t review it', () => {
    expect(w4TurnLine(row({ review_id: 9, status: 'paper_on_file' }), client)).toBe('Tasa Bookkeeping is checking this. Nothing for you to do.');
  });

  it('tells whoever can review that it’s their turn, for W-4s and W-9s', () => {
    expect(w4TurnLine(row({ review_id: 9 }), staff)).toBe('Your turn: check the signed W-4 and apply it.');
    expect(w4TurnLine(row({ form: 'w9', review_id: 9 }), { ...client, canReview: true })).toBe('Your turn: check the signed W-9 and apply it.');
  });

  it('names the worker while their link is open', () => {
    expect(w4TurnLine(row({ awaiting_worker: true }), client)).toBe('Their turn: they have the W-4 link.');
  });

  it('gives the reader the turn on a missing W-4 when they can act, and the firm when they can’t', () => {
    expect(w4TurnLine(row({}), client)).toBe('Your turn.');
    expect(w4TurnLine(row({}), { ...client, canAct: false })).toBe('Tasa Bookkeeping handles this. Nothing for you to do.');
    expect(w4TurnLine(row({ status: 'on_file_elsewhere' }), staff)).toBe('Your turn.');
  });

  it('says nothing is needed for an IRS letter, and nothing at all for a W-4 that’s done', () => {
    expect(w4TurnLine(row({ status: 'set_by_agency' }), client)).toBe('Nothing for you to do. An IRS letter set this withholding.');
    expect(w4TurnLine(row({ status: 'signed_in_app' }), client)).toBeNull();
    expect(w4TurnLine(row({ status: 'paper_on_file', redo_needed: true }), client)).toBe('Your turn.');
    expect(w4TurnLine(row({ form: 'w9', status: 'missing_no_tin' }), client)).toBeNull();
  });
});
