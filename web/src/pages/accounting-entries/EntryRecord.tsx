import type { ReactNode } from 'react';
import { CheckCircle2 } from 'lucide-react';
import { formatDate } from '@/lib/display-date';
import { formatGuamDateTimeShort } from '@/lib/utils';
import type { BookedCopy, BooksCheck, BooksLine, PaydayDetail } from '@/services/books';
import { accountName } from './AccountPicker';
import { entryName, money, panel } from './review';

interface EntryTableProps {
  lines: BooksLine[];
  debit_cents: number | null;
  credit_cents: number | null;
}

export function EntryTable({ lines, debit_cents, credit_cents }: EntryTableProps) {
  if (!lines.length) return <p className="text-gray-600">There are no amounts to show for this entry.</p>;
  const byAccount = new Map<number | null, BooksLine[]>();
  for (const line of lines) {
    const id = line.account?.id ?? null;
    const group = byAccount.get(id) ?? [];
    group.push(line);
    byAccount.set(id, group);
  }
  const rows = Array.from(byAccount.values()).flat();
  const debit = debit_cents === null ? '—' : money(debit_cents);
  const credit = credit_cents === null ? '—' : money(credit_cents);
  return <>
    <table aria-label="Entry amounts" className="hidden w-full table-fixed border-collapse text-sm sm:table">
      <thead className="border-b border-gray-200 text-left text-gray-600">
        <tr><th className="w-[31%] py-2 pr-2" scope="col">Account</th><th className="pr-2" scope="col">What it’s for</th>
          <th className="w-[18%] text-right" scope="col">Debit</th><th className="w-[18%] text-right" scope="col">Credit</th></tr>
      </thead>
      <tbody className="divide-y divide-gray-100">
        {rows.map((line, index) => <tr key={index}>
          <td className="break-words py-2 pr-2">{line.account ? accountName(line.account) : 'Choose an account'}</td>
          <td className="break-words pr-2">{line.description}</td>
          <td className="break-words text-right tabular-nums">{line.side === 'debit' ? money(line.amount_cents) : '—'}</td>
          <td className="break-words text-right tabular-nums">{line.side === 'credit' ? money(line.amount_cents) : '—'}</td>
        </tr>)}
      </tbody>
      <tfoot className="border-t-2 border-gray-200 font-semibold">
        <tr><th className="py-3 text-left" colSpan={2} scope="row">Totals</th><td className="break-words text-right tabular-nums">{debit}</td>
          <td className="break-words text-right tabular-nums">{credit}</td></tr>
      </tfoot>
    </table>
    <div className="space-y-2 sm:hidden">
      <ul aria-label="Entry amounts" className="space-y-2">
        {rows.map((line, index) => <li key={index} className="break-words rounded-lg border border-gray-200 p-3">
          <p className="font-medium">{line.account ? accountName(line.account) : 'Choose an account'}</p>
          <p className="text-sm text-gray-700">{line.description}</p>
          <LineAmounts debit={line.side === 'debit' ? money(line.amount_cents) : '—'}
            credit={line.side === 'credit' ? money(line.amount_cents) : '—'} />
        </li>)}
      </ul>
      <div className="rounded-lg bg-gray-100 p-3 font-semibold">
        <p>Totals</p><LineAmounts debit={debit} credit={credit} />
      </div>
    </div>
  </>;
}

function LineAmounts({ debit, credit }: { debit: string; credit: string }) {
  return <dl className="mt-2 grid grid-cols-2 gap-3 text-sm tabular-nums">
    <div><dt className="text-gray-600">Debit</dt><dd className="break-words">{debit}</dd></div>
    <div><dt className="text-gray-600">Credit</dt><dd className="break-words">{credit}</dd></div>
  </dl>;
}

export function EntryChecks({ data, loans, payday }: { data: PaydayDetail; loans: BooksCheck[]; payday: boolean }) {
  const checks = [
    ...(payday && data.register ? [{ pass: 'Matches the payroll register', fail: 'Doesn’t match the payroll register',
      rows: data.register, action: 'Check the amounts in the payroll register, then open this payday again.' }] : []),
    ...(payday && data.liabilities ? [{ pass: 'Matches the taxes owed', fail: 'Doesn’t match the taxes owed',
      rows: data.liabilities, action: 'Check the taxes and contributions saved with this payroll, then open this payday again.' }] : []),
    { pass: 'Matches the loan records', fail: 'Doesn’t match the loan records', rows: loans,
      action: 'Check the loan payments recorded for this payday, then open it again.' },
  ];
  const passing = checks.filter((check) => check.rows.every((row) => row.ties));
  const failing = checks.filter((check) => check.rows.some((row) => !row.ties));
  const tips = payday ? data.tips : null;
  return <section className={panel}>
    <h3 className="text-lg font-semibold">Checks</h3>
    {failing.map((check) => <div key={check.fail} className="mt-3 space-y-2 rounded-lg bg-amber-50 p-3 text-amber-950">
      <h4 className="font-semibold">{check.fail}</h4>
      <ul className="space-y-1 text-sm">{check.rows.filter((row) => !row.ties).map((row, index) =>
        <li key={index} className="break-words">{row.label} · Entry {money(row.entry_cents)} · Saved record {money(row.payroll_cents)}</li>)}</ul>
      <p className="text-sm">{check.action}</p>
    </div>)}
    {passing.length > 0 && <details className="mt-2">
      <summary className="min-h-11 cursor-pointer py-3 font-medium text-green-900">
        <CheckCircle2 aria-hidden className="mr-1 inline size-4" /> {passing.length} {passing.length === 1 ? 'check passed' : 'checks passed'}
      </summary>
      <ul className="space-y-1 pl-4 text-sm text-gray-700">{passing.map((check) => <li key={check.pass}>{check.pass}</li>)}</ul>
    </details>}
    {tips && <p className="mt-2 text-sm text-gray-600">
      Tips · {money(tips.reported_cents)} reported · {money(tips.already_paid_cents)} already paid · {money(tips.in_paychecks_cents)} in paychecks
    </p>}
  </section>;
}

export function SignedRecord({ copy, children }: { copy: BookedCopy; children?: ReactNode }) {
  return <details className="border-t border-gray-200">
    <summary className="min-h-11 cursor-pointer break-words py-3 font-medium">{entryName(copy)} · {formatDate(copy.date)} · Signed by {copy.signed_by}</summary>
    <div className="space-y-3 pb-3">
      <p className="break-words text-sm text-gray-700">Signed {formatGuamDateTimeShort(copy.signed_at)} by {copy.signed_by}</p>
      {copy.event && <p className="break-words text-sm text-gray-700">
        Withdrawn {formatGuamDateTimeShort(copy.event.at)} by {copy.event.by}. {copy.event.reason}
      </p>}
      {children}<EntryTable {...copy} />
    </div>
  </details>;
}
