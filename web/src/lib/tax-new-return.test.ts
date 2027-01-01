// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import {
  checkStartDraft, emptyStartDraft, readStartDraft, startDueDate, startForm, startInput, startLabel, startPapers, startStage, storedStartDraft,
  typedClient, usualDueDate, type StartDraft,
} from './tax-new-return';
import { hasTaxNumber } from './tax-practice';
import type { TaxWorkflowStage } from '@/services/tax-practice';

const TODAY = '2027-01-05';
const stage = (id: number, extra: Partial<TaxWorkflowStage> = {}): TaxWorkflowStage => ({
  id, name: `Stage ${id}`, slug: `stage_${id}`, description: null, color: null, position: id * 10, notify_client: false, is_active: true,
  requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none',
  platform_default_key: null, ...extra,
} as TaxWorkflowStage);
const draft = (changes: Partial<StartDraft> = {}): StartDraft => ({
  ...emptyStartDraft(), tax_year: '2026', first_name: 'Mina', last_name: 'Demo', ...changes,
});

describe('the New return form', () => {
  it('names a due date only when the usual one can be trusted', () => {
    expect(usualDueDate('1040', '2026', TODAY)).toBe('2027-04-15');
    expect(usualDueDate('1120-S', '2026', TODAY)).toBe('2027-03-15');
    expect(usualDueDate('1040', '2025', TODAY)).toBe(''); // already passed
    expect(usualDueDate('1040', '2027', TODAY)).toBe(''); // April 15, 2028 is a Saturday
    expect(usualDueDate('1040', '2032', TODAY)).toBe(''); // April 15, 2033 is the Friday before a holiday weekend
    expect(usualDueDate('GRT', '2026', TODAY)).toBe('');
    expect(usualDueDate('1040', '20', TODAY)).toBe('');
  });

  it('follows the form and year until someone sets the due date, and then keeps it', () => {
    expect(startDueDate(draft({ form: '1065' }), TODAY)).toBe('2027-03-15');
    expect(startDueDate(draft({ due_on: '2027-10-15', form: '1065' }), TODAY)).toBe('2027-10-15');
    expect(startDueDate(draft({ due_on: '' }), TODAY)).toBe('');
  });

  it('refuses a typed due date outside the supported years and never suggests one', () => {
    expect(checkStartDraft(draft({ due_on: '0207-01-01' }), TODAY)).toEqual({
      due_on: 'Enter a date with a year from 1990 to 2100.',
    });
    expect(usualDueDate('1040', '2100', TODAY)).toBe('');
  });

  it('asks which form a business files instead of guessing', () => {
    expect(startForm(draft())).toBe('1040');
    const business = draft({ client_type: 'business', business_name: 'Example Trading LLC' });
    expect(startForm(business)).toBe('');
    expect(checkStartDraft(business, TODAY)).toEqual({ form: 'Choose the form.' });
    expect(startForm(draft({ who: 'have', tax_client_id: 5, chosen_type: 'business' }))).toBe('');
    expect(startForm(draft({ who: 'have', tax_client_id: 5 }))).toBe(''); // not read yet
    expect(startForm(draft({ who: 'have', tax_client_id: 5, chosen_type: 'individual' }))).toBe('1040');
  });

  it('starts with the client when papers are asked for, and never in a stage that is off, final or needs a review or signature', () => {
    const stages = [
      stage(9, { position: 0, is_active: false }), stage(1, { requires_signature_before_entry: true }),
      stage(2, { requires_review_before_entry: true }),
      stage(6, { position: 25, requests_signature_on_entry: true }), stage(3), stage(4, { portal_action_kind: 'documents_needed' }), stage(5, { is_terminal: true }),
    ];
    expect(startStage(draft(), stages)?.id).toBe(3);
    expect(startStage(draft({ papers: ['W-2'] }), stages)?.id).toBe(4);
    expect(startStage(draft({ paper: 'Bank statement' }), stages)?.id).toBe(4);
    expect(startStage(draft({ stage_id: '5', papers: ['W-2'] }), stages)?.id).toBe(5);
    expect(startStage(draft({ stage_id: '' }), stages)).toBeUndefined();
    expect(startStage(draft(), [])).toBeUndefined();
  });

  it('says what its button does', () => {
    expect(startLabel(draft())).toBe('Add Mina and start');
    expect(startLabel(draft({ first_name: ' ' }))).toBe('Start the return');
    expect(startLabel(draft({ who: 'have' }))).toBe('Start the return');
    expect(startLabel(draft({ client_type: 'business', business_name: 'Example Trading and Supply Company LLC' }))).toBe('Add Example Trading and Sup… and start');
  });

  it('sends the whole job once, with the papers still being typed', () => {
    const input = startInput(draft({
      fee: '$1,175.50', mailing_address: 'Example St', papers: ['W-2'], paper: ' Bank statement ', business_name: 'Mina Crafts', date_of_birth: '1990-01-02',
      confirmed_client_ids: [8],
    }), [stage(4, { portal_action_kind: 'documents_needed' })], TODAY);
    expect(input).toEqual({
      request_key: expect.stringMatching(/^[0-9a-f]{32}$/),
      client: {
        client_type: 'individual', first_name: 'Mina', last_name: 'Demo', business_name: 'Mina Crafts', date_of_birth: '1990-01-02', email: null,
        phone: null, mailing_address: 'Example St', notification_preference: 'email', is_new_client: true,
      },
      confirmed_client_ids: [8],
      tax_return: {
        tax_year: 2026, return_type: 'individual', form_type: '1040', jurisdiction: 'both', priority: 'normal', due_on: '2027-04-15',
        base_fee_cents: 117550, assigned_to_id: null, reviewed_by_id: null, notes: null, tax_workflow_stage_id: 4,
      },
      requests: [{ label: 'W-2', category: 'w2' }, { label: 'Bank statement', category: 'other' }],
    });
  });

  it('never sends someone new’s details for a client the firm has', () => {
    const input = startInput(draft({ who: 'have', tax_client_id: 5, form: 'GRT', phone: '671-555-0100' }), [], TODAY);
    expect(input).toMatchObject({ tax_client_id: 5, tax_return: { return_type: 'business', jurisdiction: 'guam', form_type: 'GRT', due_on: null } });
    expect(input).not.toHaveProperty('client');
  });

  it('asks for the same paper once', () => {
    expect(startPapers(draft({ papers: ['W-2'], paper: 'w-2' }))).toEqual(['W-2']);
  });

  it('keeps everything typed across a reload except the birth date', () => {
    const typed = draft({ date_of_birth: '1990-01-02', fee: '175' });
    const stored = storedStartDraft(typed);
    expect(JSON.parse(stored)).not.toHaveProperty('date_of_birth');
    expect(readStartDraft(stored)).toEqual({ ...typed, date_of_birth: '' });
    expect(readStartDraft('not json')).toBeNull();
    expect(readStartDraft('[]')).toBeNull();
  });
});

describe('someone new, from what was typed to look for them', () => {
  it.each([
    ['rosa quan', { first_name: 'Rosa', last_name: 'Quan' }],
    ['Quan, Rosa Marie', { first_name: 'Rosa Marie', last_name: 'Quan' }],
    ['Ana de la Cruz', { first_name: 'Ana de la', last_name: 'Cruz' }],
    ['quan', { last_name: 'Quan' }],
    ['MacArthur', { last_name: 'MacArthur' }],
    ['  harbor  kitchen llc ', { client_type: 'business', business_name: 'Harbor Kitchen LLC' }],
    ['Smith & Sons', { client_type: 'business', business_name: 'Smith & Sons' }],
    ['671-555-0142', { phone: '671-555-0142' }],
    ['rosa@example.com', { email: 'rosa@example.com' }],
    ['0142', { phone: '0142' }],
    ['12', {}],
    ['CP2000', {}],
    ['LT-11', {}],
    ['', {}],
  ])('reads “%s”', (typed, expected) => {
    expect(typedClient(typed)).toEqual(expected);
  });
});

describe('tax numbers typed to look for someone', () => {
  it.each([
    '123-45-6789', '123 45 6789', '123–45–6789', '123.45.6789', '900-70-1234', '12-3456789', '12 3456789', '123456789', '123 456 789',
    'Mina 123-45-6789', '123-45-6789 Mina', 'Mina123456789', '671-555-0142 123-45-6789', 'CP2000 12-3456789', '123-45-67', '12-34567', '12-345678', '12 34567', 'Mina 12-345678', '１２３４５６７８９',
  ])('sees one in %s, and starts nobody from it', (typed) => {
    expect(hasTaxNumber(typed)).toBe(true);
    expect(typedClient(typed)).toEqual({});
  });

  it.each([
    '555-0142', '5550142', '671-555-0142', '(671) 555-0142', '6715550142', '1-671-555-0142', '+1 (671) 555-0142', '16715550142', '0142',
    '555-0142 671-555-0188', 'CP2000', 'CP 2000', 'LTR 3219C', 'DRT-2026-0012345', 'L0123456789', '202601234567', 'Mina Toves', '2026 1040', '12-31-2026', '12/31/2026', '2026-12-31', '12-3456',
  ])('leaves %s alone', (typed) => {
    expect(hasTaxNumber(typed)).toBe(false);
  });
});
