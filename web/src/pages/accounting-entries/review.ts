import { useCallback, useEffect, useRef, useState } from 'react';
import { ApiError } from '@/services/api';
import type { AccountType, BooksApi, EntryIdentity, EntrySummary, PaydayDetail, PaydayRun, PaydayStatus, Treatment } from '@/services/books';

const dollars = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' });
const signedDate = new Intl.DateTimeFormat('en-US', {
  timeZone: 'Pacific/Guam', month: 'short', day: 'numeric',
});

export function money(cents: number) {
  return dollars.format(cents / 100);
}

export function signerDate(at: string) {
  return signedDate.format(new Date(at));
}

export function entryKey(entry: EntryIdentity) {
  return `${entry.kind}-${entry.source_id}`;
}

export function entryName(entry: EntryIdentity & { person: string | null }) {
  switch (entry.kind) {
    case 'payday': return 'Payday entry';
    case 'payroll_void': return 'Void of the payday';
    case 'paycheck_reversal': return entry.person ? `Void of ${entry.person}’s paycheck` : 'Void of one paycheck';
  }
}

export interface VoidNotice {
  text: string;
  button: string;
  /** The first void it's about. */
  entry: EntrySummary;
}

/** What's left to do about a payday's voids, by what is true of each one. */
export function voidNotices(summaries: EntrySummary[]): VoidNotice[] {
  const having = (...statuses: EntrySummary['status'][]) => summaries.filter((item) => item.kind !== 'payday' && statuses.includes(item.status));
  const notice = (voids: EntrySummary[], one: string, several: string, button: string): VoidNotice[] => voids.length === 0 ? []
    : [{ text: voids.length === 1 ? `${entryName(voids[0])}${one}` : `${voids.length} voids ${several}`, button, entry: voids[0] }];
  return [
    ...notice(having('ready', 'needs_accounts'), ': its entry is below and still needs to be signed.', 'are below and still need to be signed.', 'Go to the void'),
    ...notice(having('payroll_changed'), ': payroll changed after it was signed.', 'were signed before payroll changed.', 'See what changed'),
    ...notice(having('refused'), ' can’t be booked yet.', 'can’t be booked yet.', 'See why'),
  ];
}

const runTypes = { correction: 'Correction', bonus: 'Bonus' };

/** "Correction" or "Bonus" after the date, when the run says it's one. */
export function withRunType(text: string, payday: PaydayRun) {
  return payday.run_type ? `${text} · ${runTypes[payday.run_type]}` : text;
}

export interface NextEntry {
  payday: PaydayRun;
  entry: EntrySummary;
}

/** The oldest unsigned entry that someone can work on now. Skips one payroll can't book. */
export async function findNextEntry(api: BooksApi, open: PaydayDetail, signal: AbortSignal): Promise<NextEntry | null> {
  const { entries } = await api.unsigned(signal);
  const checked = new Map<number, EntrySummary[]>([[open.pay_period_id, open.summaries]]);
  for (const waiting of entries) {
    const { id } = waiting.payday;
    const summaries = checked.get(id) ?? (await api.status(id, signal)).entries;
    checked.set(id, summaries);
    const entry = summaries.find((item) => entryKey(item) === entryKey(waiting));
    if (entry && (entry.status === 'ready' || entry.status === 'needs_accounts')) return { payday: waiting.payday, entry };
  }
  return null;
}

export function statusText(entry: EntrySummary) {
  switch (entry.status) {
    case 'ready': return 'Ready to sign';
    case 'needs_accounts': return 'Needs accounts';
    case 'payroll_changed': return 'Payroll changed after this was signed';
    case 'refused': return "Can't be booked yet";
    case 'signed': {
      const base = entry.signed_at && entry.signed_by
        ? `Signed ${signerDate(entry.signed_at)} by ${entry.signed_by}` : 'Signed';
      const num = entry.journal_number ? ` (${entry.journal_number})` : '';
      if (entry.export_status === 'imported') return `${base} · Imported${num}`;
      if (entry.export_status === 'refused') return `${base} · Refused by QuickBooks${num}`;
      if (entry.export_status === 'never_arrived') return `${base} · Marked never arrived${num}`;
      if (entry.export_status === 'downloaded') return `${base} · In QuickBooks file${num}`;
      return base;
    }
  }
}

export function paydaySummary(status: PaydayStatus): EntrySummary | undefined {
  return status.entries.find((entry) => entry.kind === 'payday');
}

export function errorMessage(error: unknown, fallback: string) {
  const body = booksConflict(error);
  if (body && 'error' in body && typeof body.error === 'string') return body.error;

  return error instanceof Error ? error.message : fallback;
}

export function isStaleBooksConflict(error: unknown): boolean {
  const body = booksConflict(error);
  return Boolean(body && 'code' in body && body.code === 'stale');
}

function booksConflict(error: unknown) {
  if (!(error instanceof ApiError) || error.status !== 409) return null;

  const body = error.data;
  return body && typeof body === 'object' ? body : null;
}

export const panel = 'min-w-0 rounded-xl border border-gray-200 bg-white p-4 sm:p-6';
export const field = 'min-h-11 w-full min-w-0 rounded-md border border-gray-300 bg-white px-3 py-2 text-gray-900';
export const target = 'min-h-11 sm:min-h-11';

export function useBooksLoad<T>(load: (signal: AbortSignal) => Promise<T>, fallback: string) {
  const [state, setState] = useState<{ data: T | null; error: string | null; loading: boolean }>({
    data: null, error: null, loading: true,
  });
  const pending = useRef<AbortController | null>(null);

  const reload = useCallback(async () => {
    pending.current?.abort();
    const controller = new AbortController();
    pending.current = controller;
    setState((old) => ({ ...old, error: null, loading: true }));
    try {
      const data = await load(controller.signal);
      if (!controller.signal.aborted) setState({ data, error: null, loading: false });
    } catch (error) {
      if (!controller.signal.aborted) {
        setState((old) => ({ ...old, error: errorMessage(error, fallback), loading: false }));
      }
    }
  }, [fallback, load]);

  useEffect(() => {
    void reload();
    return () => pending.current?.abort();
  }, [reload]);

  return { ...state, reload };
}

export function useBooksSave() {
  const working = useRef(false);
  const [saving, setSaving] = useState(false);
  const run = async (action: () => Promise<void>) => {
    if (working.current) return;
    working.current = true;
    setSaving(true);
    try {
      await action();
    } finally {
      working.current = false;
      setSaving(false);
    }
  };
  return { saving, run };
}

export function accountName(account: { number: string | null; name: string }) {
  return [account.number, account.name].filter(Boolean).join(' · ');
}

export function typeLabel(type: AccountType) {
  return type.charAt(0).toUpperCase() + type.slice(1);
}

export const treatmentLabels: Record<Treatment, string> = {
  use_account: 'Use this account',
  company_advance: 'The company lent the money',
  owed_to_lender: 'The money goes to another lender',
  reimbursement_claim: 'It pays an existing reimbursement claim',
  new_expense: 'It goes to a new expense',
  employer_contribution: 'Use a payable account and an expense account',
};

export function choiceNames(treatment: Treatment) {
  return treatmentLabels[treatment];
}
