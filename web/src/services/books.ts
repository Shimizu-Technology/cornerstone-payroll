import api from '@/services/api';

export type AccountType = 'asset' | 'liability' | 'equity' | 'income' | 'expense';
export type NewBooksAccount = { name: string; number?: string; account_type: AccountType };
export type BooksAccount = Omit<NewBooksAccount, 'number'> & { id: number; number: string | null; active: boolean; lock_version: number };
type EntryAccount = { id: number; name: string; number: string | null; type: AccountType };
export type Side = 'debit' | 'credit';
export type Treatment = 'use_account' | 'company_advance' | 'owed_to_lender' | 'reimbursement_claim' | 'new_expense' | 'employer_contribution';
export type Treatments = Partial<Record<Treatment, AccountType[] | null>>;
export type EntryKind = 'payday' | 'payroll_void' | 'paycheck_reversal';

export interface Payday {
  id: number;
  pay_date: string;
  start_date: string;
  end_date: string;
  take_home_cents: number | null;
}
export interface PaydayPage {
  paydays: Payday[];
  page: number;
  has_next_page: boolean;
}
export interface EntryIdentity {
  kind: EntryKind;
  source_id: number;
}
export interface EntrySummary extends EntryIdentity {
  date: string;
  status: 'ready' | 'needs_accounts' | 'signed' | 'payroll_changed' | 'refused';
  reason: string | null;
  debit_cents: number | null;
  signed_by: string | null;
  signed_at: string | null;
}
export interface PaydayStatus {
  entries: EntrySummary[];
  refused_reason: string | null;
}
export interface BooksLine {
  description: string;
  side: Side;
  amount_cents: number;
  account: EntryAccount | null;
}
export interface BooksCheck {
  label: string;
  payroll_cents: number;
  entry_cents: number;
  ties: boolean;
}
export interface BookedCopy extends EntryIdentity {
  id: number;
  date: string;
  signed_by: string;
  signed_at: string;
  lines: BooksLine[];
  debit_cents: number;
  credit_cents: number;
  event: { type: 'withdrawn' | 'exported'; by: string; at: string; reason: string } | null;
}
export interface BooksEntry extends EntryIdentity {
  date: string;
  fingerprint: string | null;
  missing: { key: string | null; message: string; treatments: Treatment[] }[];
  lines: BooksLine[] | null;
  debit_cents: number | null;
  credit_cents: number | null;
  loans: BooksCheck[];
  signed: BookedCopy | null;
}
export interface SetupItem {
  key: string;
  label: string;
  group: string;
  suggestion: string | null;
  new_account_type: AccountType | null;
  messages: string[];
  expected_id: number | null;
  amounts: Partial<Record<Side, number>>;
  treatments: Treatments;
}
export interface PaydayDetail {
  pay_period_id: number;
  can_sign: boolean;
  refused_reason: string | null;
  tips: { reported_cents: number; already_paid_cents: number; in_paychecks_cents: number } | null;
  register: BooksCheck[] | null;
  liabilities: BooksCheck[] | null;
  entries: BooksEntry[];
  summaries: EntrySummary[];
  account_setup: (EntryIdentity & { items: SetupItem[] })[];
  withdrawn: BookedCopy[];
}
export interface SavedChoice {
  id: number;
  key: string;
  label: string;
  treatment: Treatment;
  account: BooksAccount;
  expense_account: BooksAccount | null;
  chosen_by: string;
  chosen_at: string;
  treatments: Treatments;
}
export interface AccountChoiceInput {
  key: string;
  treatment: Treatment;
  expected_id: number | null;
  account_id?: number;
  expense_account_id?: number;
  new_account?: NewBooksAccount;
  new_expense_account?: NewBooksAccount;
}

const base = '/admin/books';

export function booksApi(companyId: number) {
  return {
    paydays: (page: number, signal: AbortSignal) =>
      api.get<PaydayPage>(`${base}/entries`, { page }, { companyId, signal }),
    status: (id: number, signal: AbortSignal) =>
      api.get<PaydayStatus>(`${base}/entries/${id}`, { summary: true }, { companyId, signal }),
    payday: (id: number, signal: AbortSignal) =>
      api.get<PaydayDetail>(`${base}/entries/${id}`, undefined, { companyId, signal }),
    accounts: (signal: AbortSignal) =>
      api.get<{ accounts: BooksAccount[]; types: AccountType[] }>(`${base}/accounts`, undefined, { companyId, signal }),
    choices: (signal: AbortSignal) =>
      api.get<{ choices: SavedChoice[] }>(`${base}/choices`, undefined, { companyId, signal }),
    history: (key: string, signal: AbortSignal) =>
      api.get<{ choices: SavedChoice[] }>(`${base}/choices/history`, { key }, { companyId, signal }),
    saveChoices: (choices: AccountChoiceInput[]) =>
      api.post<{ choices: SavedChoice[] }>(`${base}/choices/bulk`, { choices }, { companyId }),
    updateAccount: (account: BooksAccount, input: Partial<NewBooksAccount> & { active?: boolean }) =>
      api.patch<{ account: BooksAccount }>(`${base}/accounts/${account.id}`, { ...input, lock_version: account.lock_version }, { companyId }),
    sign: (id: number, { kind, source_id, fingerprint }: BooksEntry) =>
      api.post<{ status: 'signed' | 'payroll_changed'; message: string | null }>(`${base}/entries/${id}/sign`, { kind, source_id, fingerprint }, { companyId }),
    withdraw: (id: number, reason: string) =>
      api.post(`${base}/signed_entries/${id}/withdraw`, { reason }, { companyId }),
  };
}

export type BooksApi = ReturnType<typeof booksApi>;
