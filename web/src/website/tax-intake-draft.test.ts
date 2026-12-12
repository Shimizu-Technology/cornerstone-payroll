// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { emptyIntake } from './tax-intake-fields';
import { clearIntakeStorage, INTAKE_DRAFT_KEY, intakeWasSent, markIntakeSent, readIntakeDraft, saveIntakeDraft } from './tax-intake-draft';

describe('Personal Tax Intake drafts (#991)', () => {
  afterEach(() => { sessionStorage.clear(); localStorage.clear(); });

  it('keeps the step and answers in this tab only, without birth dates or bank details', () => {
    saveIntakeDraft({
      step: 'income',
      values: {
        ...emptyIntake(), first_name: 'Dana', date_of_birth: '1990-01-02', spouse_dob: '1991-02-03', wants_direct_deposit: true,
        bank_account_type: 'checking', bank_routing_number: '123456789', bank_account_number: '12345678',
        dependents: [{ name: 'Kid Synthetic', relationship: 'Son', date_of_birth: '2018-04-01' }],
      },
    });

    const raw = sessionStorage.getItem(INTAKE_DRAFT_KEY) ?? '';
    expect(raw).toContain('Dana');
    for (const secret of ['1990-01-02', '1991-02-03', '2018-04-01', '123456789', '12345678', 'checking']) expect(raw).not.toContain(secret);
    expect(localStorage.length).toBe(0);
    expect(readIntakeDraft()).toMatchObject({
      step: 'income',
      values: { first_name: 'Dana', date_of_birth: '', wants_direct_deposit: false, dependents: [{ name: 'Kid Synthetic', relationship: 'Son', date_of_birth: '' }] },
    });
  });

  it('ignores a damaged draft', () => {
    sessionStorage.setItem(INTAKE_DRAFT_KEY, '{not json');
    expect(readIntakeDraft()).toBeNull();
    sessionStorage.setItem(INTAKE_DRAFT_KEY, JSON.stringify({ step: 'elsewhere', values: {} }));
    expect(readIntakeDraft()).toBeNull();
  });

  it('replaces the draft with a sent marker, and clears both', () => {
    saveIntakeDraft({ step: 'review', values: emptyIntake() });
    markIntakeSent();
    expect(sessionStorage.getItem(INTAKE_DRAFT_KEY)).toBeNull();
    expect(intakeWasSent()).toBe(true);
    clearIntakeStorage();
    expect(sessionStorage.length).toBe(0);
  });
});
