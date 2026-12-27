import { expect, it } from 'vitest';
import { unconfirmedEmployerNote } from './annual-payroll-notes';

it('tells staff how many legacy paychecks have ambiguous employer contribution history', () => {
  expect(unconfirmedEmployerNote(1)).toBe('1 legacy paycheck has ambiguous employer contribution history: each possible copy is counted once. Reconcile its components before relying on this total.');
  expect(unconfirmedEmployerNote(2)).toBe('2 legacy paychecks have ambiguous employer contribution history: each possible copy is counted once. Reconcile their components before relying on this total.');
});
