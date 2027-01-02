// @vitest-environment jsdom

import { describe, expect, it } from 'vitest';
import { returnHistoryText } from './tax-return-history';

const text = (event_type: string, description: string, new_value: string | null = null, letter = false) => returnHistoryText({ event_type, description, new_value }, letter);

describe('returnHistoryText', () => {
  it('says what happened instead of the names of the fields', () => {
    expect(text('signature_updated', 'Signature not_needed to requested', 'requested')).toBe('Signature asked for');
    expect(text('signature_updated', 'Signature requested to signed', 'signed')).toBe('Marked as signed');
    expect(text('signature_updated', 'Signature  to waived', 'waived')).toBe('Signature marked as not needed');
    expect(text('filing_updated', 'Filing updated: filing_status, filed_at, drt_confirmation', 'filed_drt')).toBe('Marked as filed with Guam DRT');
    expect(text('filing_updated', 'Filing updated: filed_at, drt_confirmation')).toBe('Filing changed: day it was filed and Guam DRT confirmation number');
    expect(text('tax_outcome_updated', 'Tax outcome updated: tax_outcome_status, tax_outcome_amount_cents', 'refund')).toBe('Result changed: refund or amount due and amount');
    expect(text('payment_updated', 'Payment updated: base_fee_cents, payment_status', 'partially_paid')).toBe('Fee and payments changed: now partly paid');
    expect(text('portal_updated', 'Portal updated: portal_visible')).toBe('What the client can see changed: whether they see it');
    expect(text('note_updated', 'Note updated: notes')).toBe('Notes changed');
    expect(text('details_updated', 'Details updated: due_on, brand_new_field')).toBe('Return details changed: due date and brand new field');
  });

  it('leaves what a person wrote, and every line it does not know, alone', () => {
    for (const [type, line] of [
      ['sent_back', 'Sent back: Filing updated: filing_status'], ['status_changed', 'Stage changed from In Review to Filing'],
      ['approved', 'Approved. Reason: checked the filed_at date'], ['details_updated', 'Details updated by the import'], ['signature_updated', 'Signature sent_by_fax to lost'],
    ]) expect(text(type, line)).toBe(line);
  });

  it('calls a letter a letter, and names an event the server sent no words for', () => {
    expect(text('return_created', 'Return created', null, true)).toBe('Letter logged');
    expect(text('return_created', 'Return created')).toBe('Return created');
    expect(text('bill_prepared', '')).toBe('Bill prepared');
  });
});
