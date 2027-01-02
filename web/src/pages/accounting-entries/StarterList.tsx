import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import type { AccountType } from '@/services/books';
import { starterProblems, type AccountLists, type AddedAccount, type StarterEdits, type StarterRow } from './answers';
import { field, target, typeLabel } from './review';

type Edit = StarterEdits[string];

export function StarterList({ rows, lists, added, onEdit, onUse, onClose }: {
  rows: StarterRow[];
  lists: AccountLists;
  added: AddedAccount[];
  onEdit: (row: string, edit: Edit) => void;
  onUse: (rows: StarterRow[]) => void;
  onClose: () => void;
}) {
  const [checked, setChecked] = useState(false);
  const problems = checked ? starterProblems(rows, lists.accounts, added) : {};
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => heading.current?.focus(), []);
  const change = (id: string, edit: Edit) => {
    setChecked(false);
    onEdit(id, edit);
  };
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    setChecked(true);
    const [first] = Object.keys(starterProblems(rows, lists.accounts, added));
    if (first) document.getElementById(`starter-${first}`)?.focus();
    else onUse(rows);
  };
  return <form noValidate onSubmit={submit} className="mt-3 space-y-3 rounded-lg bg-gray-50 p-3 sm:p-4">
    <h4 ref={heading} tabIndex={-1} className="font-semibold">Starter list</h4>
    <p className="text-sm text-gray-700">Change these to match the names in QuickBooks. Clear the ones you don’t want. Nothing is saved yet.</p>
    {!rows.length && <p className="text-sm">There’s nothing left to suggest.</p>}
    <ul className="divide-y divide-gray-200">
      {rows.map((row) => <StarterAccount key={row.id} row={row} problem={problems[row.id]} change={(edit) => change(row.id, edit)} />)}
    </ul>
    <div className="flex flex-wrap gap-2">
      <Button type="submit" className={target} disabled={!rows.some((row) => row.on)}>Use these accounts</Button>
      <Button type="button" variant="ghost" className={target} onClick={onClose}>Close the list</Button>
    </div>
  </form>;
}

function StarterAccount({ row, problem, change }: { row: StarterRow; problem?: string; change: (edit: Edit) => void }) {
  const [suggestion] = row.id.split(':');
  const errorId = `starter-problem-${row.id}`;
  return <li className="grid grid-cols-[2.75rem_minmax(0,1fr)] gap-x-1 py-3">
    <label className="flex min-h-11 items-center justify-center">
      <input type="checkbox" className="size-5" checked={row.on} aria-label={`Use ${suggestion}`} onChange={(event) => change({ on: event.target.checked })} />
    </label>
    <div className="min-w-0 space-y-1">
      {row.existing !== null ? <p className="flex min-h-11 items-center break-words font-medium">{row.name}</p>
        : <div className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_10rem]">
          <input id={`starter-${row.id}`} className={field} aria-label={`Account name for ${suggestion}`} value={row.name} maxLength={500} disabled={!row.on}
            aria-invalid={Boolean(problem)} aria-describedby={problem ? errorId : undefined} onChange={(event) => change({ name: event.target.value })} />
          <select className={field} aria-label={`Account type for ${suggestion}`} value={row.account_type} disabled={!row.on || (row.types.length < 2 && row.account_type !== '')}
            onChange={(event) => change({ account_type: event.target.value as AccountType })}>
            {!row.account_type && <option value="">Choose a type</option>}
            {row.types.map((type) => <option key={type} value={type}>{typeLabel(type)}</option>)}
          </select>
        </div>}
      <p className="break-words text-sm text-gray-600">{alreadyThere(row)}{uses(row)}</p>
      {problem && <p id={errorId} role="alert" className="break-words text-sm font-medium text-red-800">{problem}</p>}
    </div>
  </li>;
}

function alreadyThere({ existing }: StarterRow) {
  if (existing === null) return '';
  return typeof existing === 'number' ? 'You already have this one. ' : 'You typed this one below. It will be added when you save. ';
}

function uses(row: StarterRow) {
  return row.blanks.map((blank) => blank.label.replace(/^(?:Payable a|Expense a|A)ccount for /, '')).join(', ');
}
