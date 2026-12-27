import { describe, expect, it } from 'vitest';
import type { FormsTrackerRow } from '@/services/onboarding-forms-api';
import { w4TurnLine } from './w4-turn';

const row = (overrides: Partial<FormsTrackerRow>): FormsTrackerRow => ({
  employee_id: 1, name: 'Avery Synthetic', form: 'w4', status: 'missing', status_label: 'Missing', ...overrides,
} as FormsTrackerRow);
const client = { audience: 'client' as const, firm: 'Tasa Bookkeeping', canReview: false, canAct: true, canSend: true };
const staff = { audience: 'admin' as const, firm: 'Tasa Bookkeeping', canReview: true, canAct: true, canSend: true };
const clientNoSend = { ...client, canAct: false, canSend: false };
const staffNoSend = { ...staff, canReview: false, canAct: false, canSend: false };

type Turn = FormsTrackerRow['w4_turn'];

// Every send state (the server's w4_turn, app and link alike) for each reader: a client manager who can send,
// one who can't, staff who can, and staff who can't.
const TABLE: Array<[Turn, string | null, string | null, string | null, string | null]> = [
  ['sending', 'Sending the W-4 link now.', 'Sending the W-4 link now.', 'Sending the W-4 link now.', 'Sending the W-4 link now.'],
  ['not_delivered',
    'The email didn’t reach them. Fix the address and send it again.',
    'The email didn’t reach them. Tasa Bookkeeping will fix the address and send it again.',
    'The email didn’t reach them. Fix the address and send it again.',
    'The email didn’t reach them. Ask someone at your firm who sends these to fix the address and send it again.'],
  ['not_emailed',
    'The W-4 email wasn’t sent. Send it again.',
    'The W-4 email wasn’t sent. Tasa Bookkeeping will send it again.',
    'The W-4 email wasn’t sent. Send it again.',
    'The W-4 email wasn’t sent. Ask someone at your firm who sends these to send it again.'],
  ['not_confirmed',
    'We can’t tell if the W-4 email reached them. Send it again if they don’t have it.',
    'We can’t tell if the W-4 email reached them. Tasa Bookkeeping will send it again if they don’t have it.',
    'We can’t tell if the W-4 email reached them. Send it again if they don’t have it.',
    'We can’t tell if the W-4 email reached them. Ask someone at your firm who sends these to send it again if they don’t have it.'],
  ['link', 'Their turn: they have the W-4 link.', 'Their turn: they have the W-4 link.', 'Their turn: they have the W-4 link.', 'Their turn: they have the W-4 link.'],
  ['app', 'Their turn: it’s waiting in their employee app.', 'Their turn: it’s waiting in their employee app.',
    'Their turn: it’s waiting in their employee app.', 'Their turn: it’s waiting in their employee app.'],
  ['app_not_signed_up', 'Their turn: it’s waiting in their employee app. They haven’t signed up yet.',
    'Their turn: it’s waiting in their employee app. They haven’t signed up yet.',
    'Their turn: it’s waiting in their employee app. They haven’t signed up yet.',
    'Their turn: it’s waiting in their employee app. They haven’t signed up yet.'],
  [null, 'Your turn.', 'Tasa Bookkeeping handles this. Nothing for you to do.', 'Your turn.', null],
];

describe('w4TurnLine', () => {
  describe.each(TABLE)('request %s', (turn, clientLine, clientNoSendLine, staffLine, staffNoSendLine) => {
    it('says whose turn it is for each reader', () => {
      expect(w4TurnLine(row({ w4_turn: turn }), client)).toBe(clientLine);
      expect(w4TurnLine(row({ w4_turn: turn }), clientNoSend)).toBe(clientNoSendLine);
      expect(w4TurnLine(row({ w4_turn: turn }), staff)).toBe(staffLine);
      expect(w4TurnLine(row({ w4_turn: turn }), staffNoSend)).toBe(staffNoSendLine);
    });

    it('lets a signed W-4 waiting for review win', () => {
      const waiting = row({ w4_turn: turn, review_id: 9, status: 'paper_on_file' });
      expect(w4TurnLine(waiting, client)).toBe('Tasa Bookkeeping is checking this. Nothing for you to do.');
      expect(w4TurnLine(waiting, staff)).toBe('Your turn: check the signed W-4 and apply it.');
      expect(w4TurnLine(waiting, staffNoSend)).toBe('Waiting for a reviewer. Nothing for you to do.');
    });

    it('lets an IRS letter win over an older open request', () => {
      for (const reader of [client, clientNoSend, staff, staffNoSend]) {
        expect(w4TurnLine(row({ w4_turn: turn, status: 'set_by_agency' }), reader)).toBe('Nothing for you to do. An IRS letter set this withholding.');
      }
    });
  });

  it('never tells staff who can only enter a paper W-4 to send the email', () => {
    const payrollOnly = { ...staff, canSend: false };
    expect(w4TurnLine(row({ w4_turn: 'not_emailed' }), payrollOnly)).toBe('The W-4 email wasn’t sent. Ask someone at your firm who sends these to send it again.');
    expect(w4TurnLine(row({ w4_turn: null }), payrollOnly)).toBe('Your turn.');
  });

  it('leaves the next step to the row’s own reason when it can’t be sent now', () => {
    expect(w4TurnLine(row({ w4_turn: 'not_emailed', send_block: 'Add email first' }), client)).toBe('The W-4 email wasn’t sent.');
  });

  it('asks for nothing when an update didn’t go out but a good W-4 is on file', () => {
    for (const turn of ['not_delivered', 'not_emailed', 'not_confirmed'] as const) {
      expect(w4TurnLine(row({ status: 'paper_on_file', w4_turn: turn }), { ...client, done: true })).toBeNull();
    }
  });

  it('never says they have a link when awaiting_worker is set but the request didn’t reach them', () => {
    expect(w4TurnLine(row({ awaiting_worker: true, w4_turn: 'not_delivered' }), client)).not.toMatch(/Their turn/);
    expect(w4TurnLine(row({ awaiting_worker: true, w4_turn: 'sending' }), client)).not.toMatch(/Their turn/);
  });

  it('tells whoever can review that it’s their turn, for W-4s and W-9s', () => {
    expect(w4TurnLine(row({ review_id: 9 }), staff)).toBe('Your turn: check the signed W-4 and apply it.');
    expect(w4TurnLine(row({ form: 'w9', review_id: 9 }), { ...client, canReview: true })).toBe('Your turn: check the signed W-9 and apply it.');
  });

  it('says nothing for a W-4 that’s done with no request out, and asks again for a redo', () => {
    expect(w4TurnLine(row({ status: 'signed_in_app' }), client)).toBeNull();
    expect(w4TurnLine(row({ status: 'paper_on_file', redo_needed: true }), client)).toBe('Your turn.');
    expect(w4TurnLine(row({ status: 'on_file_elsewhere' }), staff)).toBe('Your turn.');
    expect(w4TurnLine(row({ form: 'w9', status: 'missing_no_tin' }), client)).toBeNull();
  });

  it('names the request on a W-4 that’s on file when an update was asked for', () => {
    expect(w4TurnLine(row({ status: 'paper_on_file', w4_turn: 'app' }), client)).toBe('Their turn: it’s waiting in their employee app.');
  });
});
