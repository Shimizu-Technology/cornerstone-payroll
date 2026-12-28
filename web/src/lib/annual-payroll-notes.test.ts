import { expect, it } from 'vitest';
import { clientUnconfirmedEmployerNote, unconfirmedEmployerNote } from './annual-payroll-notes';

it('tells staff how many legacy paychecks have ambiguous employer contribution history', () => {
  expect(unconfirmedEmployerNote(1)).toBe('1 legacy paycheck has ambiguous employer contribution history: each possible copy is counted once. Reconcile its components before relying on this total.');
  expect(unconfirmedEmployerNote(2)).toBe('2 legacy paychecks have ambiguous employer contribution history: each possible copy is counted once. Reconcile their components before relying on this total.');
});

it('tells the client how many older paychecks have employer amounts that couldn\'t be confirmed', () => {
  expect(clientUnconfirmedEmployerNote(1, 'Tasa Bookkeeping')).toBe('1 older paycheck has employer amounts we couldn\'t confirm. Ask Tasa Bookkeeping before using this number.');
  expect(clientUnconfirmedEmployerNote(2, 'Tasa Bookkeeping')).toBe('2 older paychecks have employer amounts we couldn\'t confirm. Ask Tasa Bookkeeping before using this number.');
});
