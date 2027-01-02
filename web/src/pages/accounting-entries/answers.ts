import type { AccountChoiceInput, AccountType, BooksAccount, NewBooksAccount, SetupItem, Treatment, Treatments } from '@/services/books';

/** A new account typed on this page. Nothing is saved until the whole list is. */
export interface AddedAccount {
  id: string;
  name: string;
  number: string;
  account_type: AccountType | '';
}
/** A saved account's ID, or a new account's ID on this page. */
export type Picked = number | string | null;
export interface Answer {
  treatment: Treatment | null;
  account: Picked;
  expense: Picked;
}
export interface Answers {
  rows: Record<string, Answer>;
  added: AddedAccount[];
}
export interface Question {
  key: string;
  label: string;
  treatments: Treatments;
  suggestion?: string | null;
  new_account_type?: AccountType | null;
  suggested_type?: AccountType | null;
}
/** One account a question asks for. An employer contribution asks for two. */
export interface Blank {
  key: string;
  part: 'account' | 'expense';
  label: string;
  types: AccountType[];
  suggestion: string | null;
  /** The type the question decides, so nobody is asked. */
  decidedType: AccountType | null;
  likelyType: AccountType | null;
}
export interface AccountLists {
  accounts: BooksAccount[];
  types: AccountType[];
}

export const noAnswers: Answers = { rows: {}, added: [] };

/** Where a choice most likely goes when it may use more than one type. */
const likelyTypes: Partial<Record<Treatment, AccountType>> = { reimbursement_claim: 'liability' };

const suggestedNames: Partial<Record<Treatment, string>> = {
  company_advance: 'Employee advances',
  owed_to_lender: 'Loan payments payable',
  reimbursement_claim: 'Reimbursements payable',
  new_expense: 'Reimbursement expense',
  employer_contribution: 'Employer contributions payable',
};

export function answerFor(question: Question, answers: Answers): Answer {
  const options = Object.keys(question.treatments) as Treatment[];
  return answers.rows[question.key] ?? { treatment: options.length === 1 ? options[0] : null, account: null, expense: null };
}

export function blanksFor(question: Question, treatment: Treatment | null, types: AccountType[]): Blank[] {
  if (!treatment) return [];
  const allowed = question.treatments[treatment] ?? types;
  const only = allowed.length === 1 ? allowed[0] : null;
  const both = treatment === 'employer_contribution';
  const account: Blank = {
    key: question.key, part: 'account', label: both ? `Payable account for ${question.label}` : `Account for ${question.label}`,
    types: allowed, suggestion: suggestedNames[treatment] ?? question.suggestion ?? null,
    decidedType: only ?? question.new_account_type ?? null, likelyType: only ?? likelyTypes[treatment] ?? question.suggested_type ?? null,
  };
  return both ? [account, {
    key: question.key, part: 'expense', label: `Expense account for ${question.label}`, types: ['expense'],
    suggestion: 'Employer contributions expense', decidedType: 'expense', likelyType: 'expense',
  }] : [account];
}

const sameName = (one: string, other: string) => one.trim().toLowerCase() === other.trim().toLowerCase();

export function accountNamed(name: string, types: AccountType[], accounts: BooksAccount[], added: AddedAccount[]): Picked {
  const fits = (account: { name: string; account_type: AccountType | '' }) =>
    sameName(account.name, name) && types.some((type) => type === account.account_type);
  return (accounts.find((account) => account.active && fits(account)) ?? added.find(fits))?.id ?? null;
}

/** The account that already has this name, saved or typed on this page. Two accounts can't share one. */
function holderOf(name: string, accounts: BooksAccount[], added: AddedAccount[]): BooksAccount | AddedAccount | undefined {
  return accounts.find((account) => account.active && sameName(account.name, name)) ?? added.find((account) => sameName(account.name, name));
}

/** The account this blank suggests, if there is one of the type it needs. An account of another type with that name isn't it. */
export function suggestedAccount(blank: Blank, { accounts }: AccountLists, added: AddedAccount[]): Picked {
  if (!blank.suggestion) return null;
  return accountNamed(blank.suggestion, blank.likelyType ? [blank.likelyType] : blank.types, accounts, added);
}

/** The suggested name for a new account, unless an account already has it. */
export function newAccountName(blank: Blank, { accounts }: AccountLists, added: AddedAccount[]): string {
  return blank.suggestion && !holderOf(blank.suggestion, accounts, added) ? blank.suggestion : '';
}

function withRows(answers: Answers, rows: Answers['rows']): Answers {
  const used = new Set(Object.values(rows).flatMap((row) => [row.account, row.expense]));
  return { rows, added: answers.added.filter((account) => used.has(account.id)) };
}

export function answerTreatment(answers: Answers, key: string, treatment: Treatment | null): Answers {
  return withRows(answers, { ...answers.rows, [key]: { treatment, account: null, expense: null } });
}

export function pickAccount(answers: Answers, question: Question, part: Blank['part'], picked: Picked): Answers {
  return withRows(answers, { ...answers.rows, [question.key]: { ...answerFor(question, answers), [part]: picked } });
}

function addAccount(answers: Answers, account: Omit<AddedAccount, 'id'>): { answers: Answers; id: string } {
  const last = Math.max(0, ...answers.added.map((item) => Number(item.id.slice('new-'.length))));
  const id = `new-${last + 1}`;
  return { answers: { ...answers, added: [...answers.added, { ...account, id }] }, id };
}

export function addAndPick(answers: Answers, question: Question, blank: Blank, name: string): Answers {
  const next = addAccount(answers, { name, number: '', account_type: blank.decidedType ?? (name && blank.likelyType) ?? '' });
  return pickAccount(next.answers, question, blank.part, next.id);
}

export function editAdded(answers: Answers, id: string, change: Partial<AddedAccount>): Answers {
  return { ...answers, added: answers.added.map((account) => account.id === id ? { ...account, ...change } : account) };
}

export function dropAnswer(answers: Answers, key: string): Answers {
  return withRows(answers, Object.fromEntries(Object.entries(answers.rows).filter(([other]) => other !== key)));
}

/** Every blank that uses a new account, in page order. The first one shows its name to edit. */
export function usesOf(id: string, questions: Question[], answers: Answers, types: AccountType[]): Blank[] {
  return questions.flatMap((question) => {
    const answer = answerFor(question, answers);
    return blanksFor(question, answer.treatment, types).filter((blank) => answer[blank.part] === id);
  });
}

export function choiceInput(question: Question, expectedId: number | null, answers: Answers): AccountChoiceInput {
  const answer = answerFor(question, answers);
  const account = accountInput(answer.account, answers.added);
  const expense = answer.treatment === 'employer_contribution' ? accountInput(answer.expense, answers.added) : {};
  return {
    key: question.key, expected_id: expectedId, treatment: answer.treatment ?? 'use_account',
    account_id: account.id, new_account: account.added, expense_account_id: expense.id, new_expense_account: expense.added,
  };
}

function accountInput(picked: Picked, added: AddedAccount[]): { id?: number; added?: NewBooksAccount } {
  if (typeof picked === 'number') return { id: picked };
  const account = added.find((item) => item.id === picked);
  return account ? { added: { name: account.name, number: account.number || undefined, account_type: account.account_type as AccountType } } : {};
}

export interface StarterRow {
  id: string;
  name: string;
  account_type: AccountType | '';
  types: AccountType[];
  /** The client already has it, or it's typed below. */
  existing: Picked;
  blanks: Blank[];
  on: boolean;
}
/** What someone changed on the list, by row. */
export type StarterEdits = Record<string, Partial<Pick<StarterRow, 'name' | 'account_type' | 'on'>>>;

/** One row for each account the unanswered questions suggest. Questions that suggest the same account share it. */
export function starterRows(items: SetupItem[], answers: Answers, lists: AccountLists, edits: StarterEdits = {}): StarterRow[] {
  const { accounts, types } = lists;
  const rows = new Map<string, StarterRow>();
  for (const item of items) {
    const answer = answerFor(item, answers);
    for (const blank of blanksFor(item, answer.treatment, types)) {
      if (!blank.suggestion || answer[blank.part] !== null) continue;
      const existing = suggestedAccount(blank, lists, answers.added);
      if (existing === null && holderOf(blank.suggestion, accounts, [])) continue;
      const id = `${blank.suggestion}:${blank.likelyType}`;
      const row = rows.get(id);
      if (row) {
        row.blanks.push(blank);
        row.types = row.types.filter((type) => blank.types.includes(type));
      } else {
        rows.set(id, { id, name: blank.suggestion, account_type: blank.likelyType ?? '', types: blank.types, existing, blanks: [blank], on: true });
      }
    }
  }
  return [...rows.values()].map((row) => {
    const edit = edits[row.id] ?? {};
    const renamed = edit.name !== undefined || edit.account_type !== undefined;
    return { ...row, ...edit, existing: renamed ? null : row.existing };
  });
}

/** What's wrong with an edited starter list, by row. */
export function starterProblems(rows: StarterRow[], accounts: BooksAccount[], added: AddedAccount[]): Record<string, string> {
  const problems: Record<string, string> = {};
  const wanted = rows.filter((row) => row.on && row.existing === null);
  for (const row of wanted) {
    const holder = holderOf(row.name, accounts, added);
    const twin = wanted.find((other) => other !== row && sameName(other.name, row.name) && other.account_type !== row.account_type);
    if (!row.name.trim()) problems[row.id] = 'Enter a name for this account.';
    else if (!row.account_type) problems[row.id] = 'Choose a type for this account.';
    else if (twin) problems[row.id] = 'Another account here has this name with a different type. Change one of them.';
    else if (holder && holder.account_type !== row.account_type) problems[row.id] = otherType(holder);
  }
  return problems;
}

function otherType({ name, account_type }: BooksAccount | AddedAccount) {
  if (!account_type) return `“${name.trim()}” is also typed below, without a type. Choose its type there, or use another name here.`;
  return `“${name.trim()}” is already ${account_type === 'liability' ? 'a' : 'an'} ${account_type} account. Use another name, or choose that type.`;
}

export function acceptStarter(rows: StarterRow[], questions: Question[], answers: Answers, accounts: BooksAccount[]): Answers {
  let next = answers;
  for (const row of rows.filter((item) => item.on)) {
    let picked = row.existing ?? (row.account_type ? accountNamed(row.name, [row.account_type], accounts, next.added) : null);
    if (picked === null) {
      const added = addAccount(next, { name: row.name.trim(), number: '', account_type: row.account_type });
      next = added.answers;
      picked = added.id;
    }
    for (const blank of row.blanks) {
      const question = questions.find((item) => item.key === blank.key);
      if (question) next = { ...next, rows: { ...next.rows, [question.key]: { ...answerFor(question, next), [blank.part]: picked } } };
    }
  }
  return next;
}
