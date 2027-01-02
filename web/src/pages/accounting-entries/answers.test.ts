import { describe, expect, it } from 'vitest';
import type { AccountType, BooksAccount, SetupItem } from '@/services/books';
import {
  acceptStarter, addAndPick, answerFor, answerTreatment, blanksFor, choiceInput, dropAnswer, editAdded, noAnswers, pickAccount,
  starterProblems, starterRows, suggestedAccount, usesOf,
} from './answers';

const types: AccountType[] = ['expense', 'liability', 'asset'];
const item = (key: string, overrides: Partial<SetupItem> = {}): SetupItem => ({
  key, label: key, group: 'Wages', suggestion: 'Wages expense', new_account_type: null, suggested_type: 'expense', overpaid: null,
  messages: [], expected_id: null, amounts: {}, treatments: { use_account: null } as unknown as SetupItem['treatments'], ...overrides,
});
const account = (id: number, name: string, account_type: AccountType, active = true) =>
  ({ id, name, number: null, account_type, active }) as BooksAccount;
const lists = (...accounts: BooksAccount[]) => ({ accounts, types });
const regular = item('regular');
const overtime = item('overtime');
const tax = item('tax', { suggestion: 'Payroll taxes payable', suggested_type: 'liability' });
const firstBlank = (question: SetupItem) => blanksFor(question, 'use_account', types)[0];

describe('the starter list', () => {
  it('gives questions with the same suggestion one new account', () => {
    const rows = starterRows([regular, tax, overtime], noAnswers, lists());
    expect(rows.map((row) => [row.name, row.account_type, row.blanks.length])).toEqual([
      ['Wages expense', 'expense', 2], ['Payroll taxes payable', 'liability', 1],
    ]);
    const answers = acceptStarter(rows, [regular, tax, overtime], noAnswers, []);
    expect(answers.added).toHaveLength(2);
    expect(answers.rows.regular.account).toBe(answers.rows.overtime.account);
    expect(choiceInput(regular, null, answers).new_account).toEqual({ name: 'Wages expense', number: undefined, account_type: 'expense' });
  });

  it('uses an account the client already has', () => {
    const rows = starterRows([regular], noAnswers, lists(account(4, 'wages expense ', 'expense')));
    expect(rows[0].existing).toBe(4);
    expect(acceptStarter(rows, [regular], noAnswers, []).rows.regular.account).toBe(4);
  });

  it('doesn’t offer a retired account or one whose name belongs to another type', () => {
    expect(starterRows([regular], noAnswers, lists(account(4, 'Wages expense', 'expense', false)))[0].existing).toBeNull();
    const fixed = item('fixed', { treatments: { use_account: ['expense'] } as unknown as SetupItem['treatments'] });
    expect(starterRows([fixed], noAnswers, lists(account(4, 'Wages expense', 'asset')))).toEqual([]);
  });

  it('leaves answered questions and cleared rows alone', () => {
    const answered = pickAccount(noAnswers, regular, 'account', 9);
    const rows = starterRows([regular, overtime, tax], answered, lists());
    expect(rows[0].blanks.map((blank) => blank.key)).toEqual(['overtime']);
    const next = acceptStarter(rows.map((row) => ({ ...row, on: row.name !== 'Payroll taxes payable' })), [regular, overtime, tax], answered, []);
    expect(next.rows.regular.account).toBe(9);
    expect(next.rows.tax).toBeUndefined();
  });

  it('gives a reimbursement claim the type it most likely is, so the row can be used as it stands', () => {
    const phone = item('phone', { suggestion: 'Reimbursements', suggested_type: null,
      treatments: { reimbursement_claim: ['liability', 'asset'], new_expense: ['expense'] } });
    const rows = starterRows([phone], answerTreatment(noAnswers, 'phone', 'reimbursement_claim'), lists());
    expect(rows.map((row) => [row.name, row.account_type, row.types])).toEqual([['Reimbursements payable', 'liability', ['liability', 'asset']]]);
    expect(starterProblems(rows, [], [])).toEqual({});
  });

  it('never uses an account of another type, whether it’s suggested, renamed to or typed by hand', () => {
    const expense = account(4, 'Payroll taxes payable', 'expense');
    expect(starterRows([tax], noAnswers, lists(expense))).toEqual([]);
    expect(suggestedAccount(firstBlank(tax), lists(expense), [])).toBeNull();

    const renamed = starterRows([tax], noAnswers, lists(), { 'Payroll taxes payable:liability': { name: 'wages expense' } });
    const id = renamed[0].id;
    expect(starterProblems(renamed, [account(5, 'Wages expense', 'expense')], [])[id])
      .toBe('“Wages expense” is already an expense account. Use another name, or choose that type.');
    const typed = (account_type: AccountType | '') => [{ id: 'new-1', name: 'Wages expense', number: '', account_type }];
    expect(starterProblems(renamed, [], typed('expense'))[id]).toBe('“Wages expense” is already an expense account. Use another name, or choose that type.');
    expect(starterProblems(renamed, [], typed(''))[id])
      .toBe('“Wages expense” is also typed below, without a type. Choose its type there, or use another name here.');
    expect(starterProblems(renamed, [account(5, 'Wages expense', 'liability')], [])).toEqual({});
    expect(acceptStarter(renamed, [tax], noAnswers, [account(5, 'Wages expense', 'liability')]).rows.tax.account).toBe(5);
  });

  it('keeps what was edited while questions are answered by hand, and drops a row nothing needs', () => {
    const edits = { 'Wages expense:expense': { name: 'Shop wages' }, 'Payroll taxes payable:liability': { on: false } };
    const names = (answers = noAnswers) => starterRows([regular, overtime, tax], answers, lists(), edits).map((row) => [row.name, row.on, row.blanks.length]);
    expect(names()).toEqual([['Shop wages', true, 2], ['Payroll taxes payable', false, 1]]);
    const one = pickAccount(noAnswers, regular, 'account', 9);
    expect(names(one)).toEqual([['Shop wages', true, 1], ['Payroll taxes payable', false, 1]]);
    expect(names(pickAccount(one, overtime, 'account', 9))).toEqual([['Payroll taxes payable', false, 1]]);
  });

  it('makes one account when two rows are given the same name and type', () => {
    const benefits = item('benefits', { suggestion: 'Benefits payable', suggested_type: 'liability' });
    const rows = starterRows([tax, benefits], noAnswers, lists()).map((row) => ({ ...row, name: 'Payroll liabilities' }));
    expect(starterProblems(rows, [], [])).toEqual({});
    expect(acceptStarter(rows, [tax, benefits], noAnswers, []).added).toHaveLength(1);
  });

  it('says what’s wrong before it fills anything', () => {
    const rows = starterRows([regular, tax], noAnswers, lists());
    expect(Object.values(starterProblems(rows.map((row) => ({ ...row, name: ' ' })), [], []))).toEqual(Array(2).fill('Enter a name for this account.'));
    expect(Object.values(starterProblems(rows.map((row) => ({ ...row, name: 'Payroll' })), [], [])))
      .toEqual(Array(2).fill('Another account here has this name with a different type. Change one of them.'));
    expect(starterProblems([{ ...rows[0], account_type: '' }], [], [])[rows[0].id]).toBe('Choose a type for this account.');
  });
});

describe('a new account shared by several questions', () => {
  const shared = (() => {
    const first = addAndPick(noAnswers, regular, firstBlank(regular), 'Kitchen wages');
    return pickAccount(first, overtime, 'account', first.added[0].id);
  })();

  it('is renamed everywhere at once and sent with every question', () => {
    const renamed = editAdded(shared, shared.added[0].id, { name: 'Shop wages' });
    expect([regular, overtime].map((question) => choiceInput(question, null, renamed).new_account?.name)).toEqual(['Shop wages', 'Shop wages']);
  });

  it('stays while one question uses it, then goes', () => {
    const one = dropAnswer(shared, 'regular');
    expect(usesOf(shared.added[0].id, [regular, overtime], one, types).map((blank) => blank.key)).toEqual(['overtime']);
    expect(dropAnswer(one, 'overtime').added).toEqual([]);
  });
});

it('asks for two accounts for an employer contribution and none until a choice of treatment', () => {
  const question = item('match', { treatments: { use_account: null, employer_contribution: ['liability'] } as unknown as SetupItem['treatments'] });
  expect(answerFor(question, noAnswers).treatment).toBeNull();
  expect(blanksFor(question, null, types)).toEqual([]);
  expect(blanksFor(question, 'employer_contribution', types).map((blank) => [blank.part, blank.decidedType])).toEqual([['account', 'liability'], ['expense', 'expense']]);
});
