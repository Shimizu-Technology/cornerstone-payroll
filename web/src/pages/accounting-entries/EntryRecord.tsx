import { useId, useState } from 'react';
import { CheckCircle2, ChevronRight } from 'lucide-react';
import { formatDate } from '@/lib/display-date';
import { formatGuamDateTimeShort } from '@/lib/utils';
import type { AccountTotal, BookedCopy, BooksCheck, PaydayDetail } from '@/services/books';
import { accountName, entryName, money, panel } from './review';

export function EntryTable({ accounts, debit_cents, credit_cents }: {
  accounts: AccountTotal[];
  debit_cents: number | null;
  credit_cents: number | null;
}) {
  if (!accounts.length) return <p className="text-gray-600">There are no amounts to show for this entry.</p>;
  return <table aria-label="Entry amounts" className="w-full table-fixed border-collapse text-sm">
    <thead className="border-b border-gray-200 text-left text-gray-600">
      <tr><th className="py-2" scope="col">Account</th><th className="w-[27%] text-right sm:w-[18%]" scope="col">Debit</th>
        <th className="w-[27%] text-right sm:w-[18%]" scope="col">Credit</th></tr>
    </thead>
    {accounts.map((total) => <AccountRows key={total.account?.id ?? 'none'} total={total} />)}
    <tfoot className="border-t-2 border-gray-200 font-semibold">
      <tr><th className="py-3 text-left" scope="row">Totals</th><Amount cents={debit_cents} /><Amount cents={credit_cents} /></tr>
    </tfoot>
  </table>;
}

function AccountRows({ total }: { total: AccountTotal }) {
  const [open, setOpen] = useState(false);
  const id = useId();
  return <tbody id={id} className="border-b border-gray-100">
    <tr>
      <th scope="row" className="text-left font-medium">
        <button type="button" aria-expanded={open} aria-controls={id} onClick={() => setOpen(!open)}
          className="flex min-h-11 w-full min-w-0 items-center gap-1 rounded-md py-2 pr-2 text-left hover:bg-gray-50">
          <ChevronRight aria-hidden className={`size-4 shrink-0 text-gray-500 ${open ? 'rotate-90' : ''}`} />
          <span className="min-w-0 break-words">{total.account ? accountName(total.account) : 'No account chosen yet'}</span>
        </button>
      </th>
      <Amount cents={total.debit_cents || null} /><Amount cents={total.credit_cents || null} />
    </tr>
    {open && total.lines.map((line, index) => <tr key={index} className="bg-gray-50 align-top text-gray-700">
      <td className="break-words py-2 pl-5 pr-2">
        {line.person && <span className="block text-gray-950">{line.person}</span>}{line.description}
      </td>
      <Amount cents={line.side === 'debit' ? line.amount_cents : null} /><Amount cents={line.side === 'credit' ? line.amount_cents : null} />
    </tr>)}
  </tbody>;
}

function Amount({ cents }: { cents: number | null }) {
  return <td className="break-words py-2 text-right tabular-nums">{cents === null ? '—' : money(cents)}</td>;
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

export function SignedRecord({ copy }: { copy: BookedCopy }) {
  return <details className="border-t border-gray-200">
    <summary className="min-h-11 cursor-pointer break-words py-3 font-medium">{entryName(copy)} · {formatDate(copy.date)} · Signed by {copy.signed_by}</summary>
    <div className="space-y-3 pb-3">
      <p className="break-words text-sm text-gray-700">Signed {formatGuamDateTimeShort(copy.signed_at)} by {copy.signed_by}</p>
      {copy.event?.type === 'withdrawn' && <p className="break-words text-sm text-gray-700">
        Withdrawn {formatGuamDateTimeShort(copy.event.at)} by {copy.event.by}. {copy.event.reason}
      </p>}
      <EntryTable accounts={copy.accounts} debit_cents={copy.debit_cents} credit_cents={copy.credit_cents} />
    </div>
  </details>;
}
