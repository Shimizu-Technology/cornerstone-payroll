import api from '@/services/api';

export type AccountType = 'asset' | 'liability' | 'equity' | 'income' | 'expense';
export type NewBooksAccount = { name: string; number?: string; account_type: AccountType };
export type BooksAccount = Omit<NewBooksAccount, 'number'> & { id: number; number: string | null; active: boolean; lock_version: number };
type EntryAccount = { id: number; name: string; number: string | null; type: AccountType };
export type Side = 'debit' | 'credit';
export type Treatment = 'use_account' | 'company_advance' | 'owed_to_lender' | 'reimbursement_claim' | 'new_expense' | 'employer_contribution';
export type Treatments = Partial<Record<Treatment, AccountType[] | null>>;
export type EntryKind = 'payday' | 'payroll_void' | 'paycheck_reversal';
export type QuickBooksEdition = 'quickbooks_online' | 'quickbooks_desktop';
export type ExportStatus = 'not_exported' | 'downloaded' | 'imported' | 'refused' | 'never_arrived';
export type ImportOutcome = 'downloaded' | 'imported' | 'refused' | 'never_arrived' | 'not_sent';
export type StaffImportOutcome = 'downloaded' | 'imported' | 'refused';

export interface LatestExport {
  batch_id: number;
  edition: QuickBooksEdition;
  by: string;
  at: string;
  import_status: ImportOutcome;
  import_note: string | null;
  import_status_updated_by: string | null;
  import_status_updated_at: string | null;
  re_export: boolean;
}

export interface PriorRevisionExport {
  signed_entry_id: number;
  journal_number: string;
  import_status: ImportOutcome;
  all_refused?: boolean;
  by: string;
  marked_by?: string | null;
  marked_at?: string | null;
  at: string;
}

export interface Payday {
  id: number;
  pay_date: string;
  start_date: string;
  end_date: string;
  /** What the run itself records. A regular payday has none. */
  run_type: 'correction' | 'bonus' | null;
  take_home_cents: number | null;
}
export type PaydayRun = Omit<Payday, 'take_home_cents'>;
/** An entry nobody has signed yet. Check its status before offering it. */
export interface UnsignedEntry extends EntryIdentity {
  payday: PaydayRun;
  date: string;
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
  /** Whose paycheck a void of one paycheck reverses. */
  person: string | null;
  debit_cents: number | null;
  signed_by: string | null;
  signed_at: string | null;
  journal_number?: string | null;
  export_status?: ExportStatus;
}
export interface PaydayStatus {
  entries: EntrySummary[];
  refused_reason: string | null;
}
/** One account's total on an entry, with the lines behind it. Both sides show; they're never netted. */
export interface AccountTotal {
  account: EntryAccount | null;
  debit_cents: number;
  credit_cents: number;
  lines: { description: string; side: Side; amount_cents: number; person: string | null }[];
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
  person: string | null;
  accounts: AccountTotal[];
  debit_cents: number;
  credit_cents: number;
  event: { type: 'withdrawn' | 'exported'; by: string; at: string; reason: string } | null;
  journal_number?: string | null;
  export_status?: ExportStatus;
  export_count?: number;
  latest_export?: LatestExport | null;
  seen_token?: string | null;
}
export interface BooksEntry extends EntryIdentity {
  date: string;
  fingerprint: string | null;
  missing: { key: string | null; message: string; treatments: Treatment[] }[];
  accounts: AccountTotal[] | null;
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
  /** The type the item decides, so nobody is asked. */
  new_account_type: AccountType | null;
  suggested_type: AccountType | null;
  /** Take-home pay below zero: money to get back from these people. */
  overpaid: { people: number; person: string | null; cents: number } | null;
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
export interface ExportableEntry extends EntryIdentity {
  id: number;
  pay_period_id: number;
  pay_date: string;
  start_date: string | null;
  end_date: string | null;
  run_type: 'correction' | 'bonus' | null;
  date: string;
  debit_cents: number;
  credit_cents: number;
  signed_by: string;
  signed_at: string;
  person: string | null;
  journal_number: string | null;
  export_status: ExportStatus;
  export_count: number;
  latest_export: LatestExport | null;
  seen_token?: string | null;
  payroll_changed?: boolean;
  prior_revision_exports?: PriorRevisionExport[];
  quickbooks_names?: string[];
  missing_name_warnings?: string[];
  online_blockers?: string[];
  desktop_blockers?: string[];
}
export interface ExportBatchEntry {
  id: number;
  signed_entry_id: number;
  pay_period_id: number | null;
  pay_date: string | null;
  run_type: 'correction' | 'bonus' | null;
  kind: EntryKind | null;
  source_id: number | null;
  date: string | null;
  person: string | null;
  withdrawn: boolean;
  journal_number: string;
  part_index: number;
  row_count: number;
  debit_cents: number;
  credit_cents: number;
  re_export: boolean;
  re_export_reason: string | null;
  import_status: ImportOutcome;
  import_note: string | null;
  import_status_updated_by: string | null;
  import_status_updated_at: string | null;
  seen_token?: string | null;
  can_retry: boolean;
}
export interface ExportBatch {
  id: number;
  edition: QuickBooksEdition;
  filename: string;
  file_count: number;
  row_count: number;
  entry_count: number;
  debit_cents: number;
  credit_cents: number;
  file_fingerprint: string;
  file_fingerprints: { filename: string; sha256: string; rows: number; journal_numbers: string[] }[];
  downloaded_by: string;
  downloaded_at: string;
  entries: ExportBatchEntry[];
}
export interface BooksExportsResponse {
  edition: QuickBooksEdition;
  can_export: boolean;
  max_entries_per_export?: number;
  signed_entries: ExportableEntry[];
  has_more_entries?: boolean;
  batches: ExportBatch[];
  has_more_batches?: boolean;
}
export interface ExportEntryRequest {
  signed_entry_id: number;
  seen_token: string;
  confirmed?: boolean;
}
export interface ExportDownloadRequest {
  edition: QuickBooksEdition;
  entries: ExportEntryRequest[];
  retry_batch_id?: number;
}
export interface WithdrawOptions {
  seenToken?: string | null;
  acknowledgeImported?: boolean;
  acknowledgeExported?: boolean;
}
export interface ImportStatusUpdateItem {
  signed_entry_id: number;
  status: StaffImportOutcome;
  note?: string;
}
export interface ImportStatusUpdateOptions {
  markWaitingImported?: boolean;
  markNeverArrived?: boolean;
  changeRefused?: boolean;
}

const base = '/admin/books';

export function booksApi(companyId: number) {
  return {
    paydays: (page: number, signal: AbortSignal) =>
      api.get<PaydayPage>(`${base}/entries`, { page }, { companyId, signal }),
    status: (id: number, signal: AbortSignal) =>
      api.get<PaydayStatus>(`${base}/entries/${id}`, { summary: true }, { companyId, signal }),
    unsigned: (signal: AbortSignal) =>
      api.get<{ entries: UnsignedEntry[] }>(`${base}/entries/unsigned`, undefined, { companyId, signal }),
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
    withdraw: (id: number, reason: string, options: WithdrawOptions = {}) =>
      api.post(`${base}/signed_entries/${id}/withdraw`, {
        reason,
        ...(options.seenToken ? { seen_token: options.seenToken } : {}),
        ...(options.acknowledgeImported ? { acknowledge_imported: true } : {}),
        ...(options.acknowledgeExported ? { acknowledge_exported: true } : {}),
      }, { companyId }),
    exports: (signal: AbortSignal, cursor?: { beforeBatchId?: number; beforeEntryId?: number }) =>
      api.get<BooksExportsResponse>(
        `${base}/exports`,
        cursor?.beforeBatchId
          ? { before_batch_id: cursor.beforeBatchId }
          : cursor?.beforeEntryId
            ? { before_entry_id: cursor.beforeEntryId }
            : undefined,
        { companyId, signal },
      ),
    saveEdition: (edition: QuickBooksEdition) =>
      api.patch<{ edition: QuickBooksEdition }>(`${base}/exports/settings`, { edition }, { companyId }),
    downloadExport: (input: ExportDownloadRequest) =>
      api.postBlob(`${base}/exports`, input as unknown as Record<string, unknown>, { companyId }),
    updateImportStatus: (batchId: number, entries: ImportStatusUpdateItem[], options: ImportStatusUpdateOptions = {}) =>
      api.post<{ batch: ExportBatch }>(
        `${base}/exports/${batchId}/import_status`,
        {
          ...(options.markNeverArrived
            ? { mark_never_arrived: true }
            : options.markWaitingImported
              ? { mark_waiting_imported: true }
              : { entries }),
          ...(options.changeRefused ? { change_refused: true } : {}),
        },
        { companyId },
      ),
  };
}

export type BooksApi = ReturnType<typeof booksApi>;
