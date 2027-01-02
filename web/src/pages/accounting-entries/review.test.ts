// @vitest-environment jsdom
import { describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { BooksApi, EntryKind, EntrySummary, PaydayDetail, UnsignedEntry } from '@/services/books';
import { entryName, errorMessage, findNextEntry, isStaleBooksConflict, voidNotices } from './review';

describe('accounting entry conflicts', () => {
  it('recognizes only tagged stale conflicts', () => {
    expect(isStaleBooksConflict(new ApiError('This account changed.', 409, undefined, { code: 'stale' }))).toBe(true);
    expect(isStaleBooksConflict(new ApiError('Another account has that number.', 409, undefined, { row: 0 }))).toBe(false);
    expect(isStaleBooksConflict(new ApiError('Another account has that name.', 409))).toBe(false);
    expect(isStaleBooksConflict(new ApiError('Bad request.', 422, undefined, { code: 'stale' }))).toBe(false);
  });

  it('keeps the server message for a taken name or number', () => {
    const message = 'Another active account already uses that name or number.';
    const error = new ApiError(`${message} Reload the record and review the latest values before trying again.`, 409, undefined, { error: message });
    expect(errorMessage(error, 'Could not save.')).toBe(message);
  });
});

describe('entry names', () => {
  it('names the person whose paycheck was voided', () => {
    expect(entryName({ kind: 'paycheck_reversal', source_id: 1, person: 'Suri Example' })).toBe('Void of Suri Example’s paycheck');
    expect(entryName({ kind: 'paycheck_reversal', source_id: 1, person: null })).toBe('Void of one paycheck');
    expect(entryName({ kind: 'payroll_void', source_id: 1, person: null })).toBe('Void of the payday');
  });
});

describe('what to say about voids', () => {
  const entry = (source_id: number, status: EntrySummary['status'], person: string | null = null): EntrySummary => ({
    kind: person ? 'paycheck_reversal' : 'payroll_void', source_id, status, person, date: '2026-12-18', reason: null, debit_cents: 1, signed_by: null, signed_at: null,
  });
  const said = (...entries: EntrySummary[]) => voidNotices(entries).map(({ text, button, entry: first }) => [text, button, first.source_id]);

  it('says what is true of one void', () => {
    expect(said(entry(1, 'signed'))).toEqual([]);
    expect(said(entry(1, 'ready', 'Suri Example'))).toEqual([['Void of Suri Example’s paycheck: its entry is below and still needs to be signed.', 'Go to the void', 1]]);
    expect(said(entry(1, 'payroll_changed'))).toEqual([['Void of the payday: payroll changed after it was signed.', 'See what changed', 1]]);
    expect(said(entry(1, 'refused'))).toEqual([['Void of the payday can’t be booked yet.', 'See why', 1]]);
  });

  it('keeps several voids apart by what each one needs', () => {
    expect(said(entry(1, 'refused'), entry(2, 'ready'), entry(3, 'signed'), entry(4, 'needs_accounts'), entry(5, 'payroll_changed'), entry(6, 'refused'))).toEqual([
      ['2 voids are below and still need to be signed.', 'Go to the void', 2],
      ['Void of the payday: payroll changed after it was signed.', 'See what changed', 5],
      ['2 voids can’t be booked yet.', 'See why', 1],
    ]);
  });
});

describe('the next entry to work on', () => {
  const waiting = (id: number, kind: EntryKind, source_id: number, date: string): UnsignedEntry => ({
    payday: { id, pay_date: date, start_date: date, end_date: date, run_type: null }, kind, source_id, date,
  });
  const summary = (kind: EntryKind, source_id: number, status: EntrySummary['status']): EntrySummary => ({
    kind, source_id, status, date: '2026-12-10', reason: null, person: null, debit_cents: 10_000, signed_by: null, signed_at: null,
  });
  const open = { pay_period_id: 1, summaries: [summary('payday', 1, 'signed'), summary('paycheck_reversal', 8, 'ready')] } as PaydayDetail;
  const books = (entries: UnsignedEntry[], statuses: Record<number, EntrySummary[]> = {}) => {
    const status = vi.fn(async (id: number) => ({ entries: statuses[id], refused_reason: null }));
    return { api: { unsigned: async () => ({ entries }), status } as unknown as BooksApi, status };
  };
  const signal = new AbortController().signal;

  it('offers a void on the open payday without asking the server about it again', async () => {
    const { api, status } = books([waiting(1, 'paycheck_reversal', 8, '2026-12-11'), waiting(2, 'payday', 2, '2026-12-24')]);
    expect((await findNextEntry(api, open, signal))?.entry.source_id).toBe(8);
    expect(status).not.toHaveBeenCalled();
  });

  it('skips entries payroll can’t book and offers the oldest one left', async () => {
    const { api, status } = books([waiting(2, 'payday', 2, '2026-12-10'), waiting(2, 'payroll_void', 2, '2026-12-11'), waiting(3, 'payday', 3, '2026-12-24')],
      { 2: [summary('payday', 2, 'refused'), summary('payroll_void', 2, 'refused')], 3: [summary('payday', 3, 'needs_accounts')] });
    expect((await findNextEntry(api, open, signal))?.payday.id).toBe(3);
    expect(status).toHaveBeenCalledTimes(2);
  });

  it('offers nothing when everything is signed', async () => {
    expect(await findNextEntry(books([]).api, open, signal)).toBeNull();
  });
});
