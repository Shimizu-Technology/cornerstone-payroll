import { Input } from '@/components/ui/input';
import { formatCurrency, formatDate, formatGuamDate } from '@/lib/utils';
import { earliest, missingDecision, type PreviewRow, type Selection } from './catchUps';

const exclusions: Record<string, string> = {
  not_paper: 'This payment is not a paper check.',
  paid: 'Already paid.',
  voided: 'Voided check.',
  superseded: 'Already linked as a payroll duplicate.',
  confirmation: 'A confirmation number is already on file.',
  reconciliation: 'This check has reconciliation history.',
  proof: 'Payment evidence is on file or pending.',
  inconsistent_print_history: 'The print count and print history disagree.',
  current_package: 'In a current print package.',
  non_fit_allocation: 'Only FIT deposits can have a payroll allocation here.',
  pre_tracking_allocation: 'This early FIT check already has a payroll allocation.',
  wrong_recipient: 'The FIT recipient must be Treasurer of Guam.',
  invalid_allocation: 'The existing allocation does not match one eligible FIT payroll.',
  no_unique_fit_balance: 'No single FIT payroll balance matches this check.',
  competing_proof: 'Another payment record for this payroll needs review.',
  ambiguous_fit_checks: 'Multiple checks match the same FIT balance.',
};

const types: Record<string, string> = { grt: 'GRT', tax_deposit: 'FIT deposit', w1_balance: 'W-1 balance', swica: 'SWICA' };
const toggle = 'flex min-h-11 cursor-pointer items-center gap-2 font-medium';
const box = 'size-5 shrink-0 accent-primary-700';
const cell = 'block min-w-0 md:table-cell md:px-4 md:py-4';

export interface Edit {
  choice: Selection;
  selected: boolean;
}

interface Editor {
  edits: Record<number, Edit>;
  change: (id: number, edit: Edit) => void;
  today: string;
}

export function ReviewTable({ rows, editor }: { rows: PreviewRow[]; editor?: Editor }) {
  return (
    <table className="block w-full table-fixed text-left text-sm text-neutral-800 md:table">
      <thead className="hidden border-y border-neutral-200 bg-neutral-50 text-xs text-neutral-600 md:table-header-group">
        <tr>
          <th className="w-[26%] px-4 py-3">Check / payee</th>
          <th className="w-[18%] px-4 py-3 text-right">Amount</th>
          <th className="w-48 px-4 py-3">Dates (Guam)</th>
          <th className="px-4 py-3">Payment details</th>
        </tr>
      </thead>
      <tbody className="block divide-y divide-neutral-200 md:table-row-group">
        {rows.map(row => <CheckRow key={row.id} row={row} editor={editor} />)}
      </tbody>
    </table>
  );
}

function CheckRow({ row, editor }: { row: PreviewRow; editor?: Editor }) {
  const { before, collision, exclusion } = row;
  const label = before.check_number ? '#' + before.check_number : 'Payment ' + row.id + ' (no check number)';
  const edit = editor?.edits[row.id];
  const choice = edit?.choice;
  const update = (patch: Partial<Selection>) => {
    if (edit) editor?.change(row.id, { ...edit, choice: { ...edit.choice, ...patch } });
  };
  const date = choice?.assumed_date ?? row.assumed_date;
  const year = Number(date.slice(0, 4));
  const conflict = date === row.assumed_date ? row.date_conflict : row.original_date && row.original_date !== date;
  const yearChange = date === row.assumed_date ? row.year_change : row.original_year && row.original_year !== year;
  const issue = editor && edit?.selected && missingDecision(row, edit.choice, editor.today);
  const issueId = issue ? 'check-issue-' + row.id : undefined;
  return (
    <tr className="grid grid-cols-[minmax(0,1fr)_auto] gap-2 p-4 align-top [overflow-wrap:anywhere] md:table-row">
      <td className={cell}>
        {editor && edit ? (
          <label className={toggle + ' text-primary-800'}>
            <input className={box} type="checkbox" aria-label={'Select ' + label} aria-describedby={issueId} checked={edit.selected}
              onChange={event => editor.change(row.id, { ...edit, selected: event.target.checked })} />
            {label}
          </label>
        ) : <strong>{label}</strong>}
        <p className="font-semibold">{before.payable_to}</p>
        <p className="text-neutral-600 first-letter:uppercase">{types[before.check_type] ?? before.check_type.replaceAll('_', ' ')}</p>
      </td>
      <td className={cell + ' text-right font-semibold tabular-nums'}>{formatCurrency(before.amount)}</td>
      <td className={cell + ' col-span-2 space-y-1'}>
        <p>Created {formatGuamDate(before.created_at)}</p>
        {row.original_date && <p className="text-neutral-600">Original {formatDate(row.original_date)}</p>}
        {choice && editor && <Input label="Assumed paid date" aria-label={'Assumed paid date for ' + label}
          type="date" aria-describedby={issueId} min={row.end_date ?? earliest} max={editor.today} value={date}
          onChange={event => {
            const next = event.target.value;
            update({ assumed_date: next, approve_1099: choice.approve_1099 && next.slice(0, 4) === date.slice(0, 4) });
          }} />}
        {choice && date && conflict && <p className="text-warning-800">Differs from original date.</p>}
        {choice && date && yearChange && <p className="font-medium text-warning-800">Year changes from {row.original_year} to {year}.</p>}
      </td>
      <td className={cell + ' col-span-2 space-y-1'}>
        {exclusion && <p className="font-medium">{exclusions[exclusion] ?? exclusion.replaceAll('_', ' ')}</p>}
        {collision === 'supersede_only' && <p className="font-medium text-warning-800">Same number and amount. Review for supersession in Payments. This check cannot be marked paid here.</p>}
        {row.collisions.map(match => (
          <p key={match.id} className="text-warning-800">
            Same check number as payroll check #{match.check_number} · {match.payee} · {formatCurrency(match.net_pay)} · period ending {formatDate(match.end_date)}
          </p>
        ))}
        {choice && row.link && row.end_date && <p>{row.link === 'new' ? 'Link FIT to' : 'Keep FIT link to'} payroll ending {formatDate(row.end_date)}.</p>}
        {choice && row.pre_tracking && <p>Before FIT tracking. No payroll link.</p>}
        {choice && !before.printed_at && <p className="text-neutral-600">Issued outside the app</p>}
        {choice && before.printed_at && <p className="text-neutral-600">Printed {formatGuamDate(before.printed_at)}</p>}
        {choice && row.tax_year_1099 && (
          <label className={toggle}>
            <input className={box} type="checkbox" aria-describedby={issueId} checked={choice.approve_1099} disabled={!year}
              onChange={event => update({ approve_1099: event.target.checked })} />
            Approve {year || 'proposed'} 1099-NEC amount of {formatCurrency(before.amount)} for {label}
          </label>
        )}
        {choice && collision === 'separate_instrument_required' && <>
          <label className={toggle}>
            <input className={box} type="checkbox" aria-describedby={issueId} checked={choice.separate_instrument}
              onChange={event => update({ separate_instrument: event.target.checked })} />
            This is a separate check <span className="sr-only">for {label}</span>
          </label>
          <Input label={'Reason for separate check ' + label} aria-describedby={issueId} value={choice.separate_reason}
            onChange={event => update({ separate_reason: event.target.value })} />
        </>}
        {issue && <p id={issueId} className="font-medium text-danger-700">{issue}</p>}
      </td>
    </tr>
  );
}
