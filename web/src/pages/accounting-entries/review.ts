import { useCallback, useEffect, useRef, useState } from 'react';
import { ApiError } from '@/services/api';
import type { AccountType, EntryIdentity, EntrySummary, PaydayStatus, Treatment } from '@/services/books';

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

export function entryName(entry: EntryIdentity) {
  return entry.kind === 'payday' ? 'Payday entry' : 'Void entry';
}

export function statusText(entry: EntrySummary) {
  switch (entry.status) {
    case 'ready': return 'Ready to sign';
    case 'needs_accounts': return 'Needs accounts';
    case 'payroll_changed': return 'Payroll changed after this was signed';
    case 'refused': return "Can't be booked yet";
    case 'signed': return entry.signed_at && entry.signed_by
      ? `Signed ${signerDate(entry.signed_at)} by ${entry.signed_by}` : 'Signed';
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
