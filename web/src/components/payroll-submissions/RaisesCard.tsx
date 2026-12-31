import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Plus, Trash2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatCurrency } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { raiseBasisChanged, raiseBasisText, raiseNewPayLabel, raisePayText } from '@/lib/raisePay';
import type { ChangeRow, PickerEmployee } from '@/services/payrollSubmissions';

export type RaiseRow = ChangeRow & { key: string };

// The date most of the raises already share, so an update opens the way it was sent.
function sharedStart(rows: RaiseRow[], fallback: string): string {
  const counts = new Map<string, number>();
  rows.forEach(row => { const date = row.effective_date || fallback; counts.set(date, (counts.get(date) || 0) + 1); });
  return [...counts].sort((a, b) => b[1] - a[1])[0]?.[0] || fallback;
}

/**
 * Everyone getting new pay this payday, in one list: the person, what they're
 * paid now, the new pay, and one start date for all with a different one for
 * anybody who needs it. Each person is one wage_change row, as before.
 */
export function RaisesCard({ rows, employees, defaultStart, firm, errors, onAdd, onUpdate, onRemove }: {
  rows: RaiseRow[]; employees: PickerEmployee[];
  /** The first day of the pay period. */
  defaultStart: string; firm: string;
  /** What's wrong with a row, by its key, shown beside that person. */
  errors: Record<string, string[]>;
  onAdd: (start: string) => void; onUpdate: (key: string, patch: Partial<ChangeRow>) => void; onRemove: (key: string) => void;
}): ReactElement {
  const [start, setStart] = useState(() => sharedStart(rows, defaultStart));
  const [ownDate, setOwnDate] = useState<ReadonlySet<string>>(() => new Set(rows.filter(row => (row.effective_date || defaultStart) !== sharedStart(rows, defaultStart)).map(row => row.key)));
  const listRef = useRef<HTMLUListElement>(null);
  const addRef = useRef<HTMLButtonElement>(null);
  // Adding opens on the new person's box; removing stays on the Add button.
  const move = useRef<'new' | 'add' | null>(null);
  useEffect(() => {
    if (move.current === 'new') listRef.current?.querySelector<HTMLSelectElement>('li:last-child select')?.focus();
    if (move.current === 'add') addRef.current?.focus();
    move.current = null;
  }, [rows.length]);

  // Pay set each payday has no one amount to raise; the server says so with null.
  const listed = employees.filter(person => person.pay_now !== null);
  const moveAll = (date: string): void => {
    setStart(date);
    rows.filter(row => !ownDate.has(row.key)).forEach(row => onUpdate(row.key, { effective_date: date || undefined }));
  };
  const separate = (row: RaiseRow, on: boolean): void => {
    setOwnDate(keys => { const next = new Set(keys); if (on) next.add(row.key); else next.delete(row.key); return next; });
    if (!on) onUpdate(row.key, { effective_date: start || undefined });
  };

  return <section aria-labelledby="raises-title" className="min-w-0 space-y-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
    <div>
      <h4 id="raises-title" className="font-semibold text-neutral-900">Raises</h4>
      <p className="text-sm text-neutral-600">List everyone whose pay is changing. {firm} checks each one before anyone’s pay changes.</p>
    </div>
    {rows.length > 0 && <>
      <div className="sm:max-w-xs"><Input label="Raises start on" type="date" value={start} onChange={event => moveAll(event.target.value)}
        helperText={start === defaultStart ? 'The first day of this pay period.' : undefined} /></div>
      <ul ref={listRef} aria-label="Raises" className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
        {rows.map((row, index) => {
          const person = employees.find(employee => employee.id === row.employee_id);
          const now = person?.pay_now;
          const name = person?.name || row.employee_name;
          const own = ownDate.has(row.key);
          const typed = Number((row.new_wage || '').replace(/[$,\s]/g, ''));
          // Their pay was set up differently after this was sent: the amount keeps what it was for.
          const otherBasis = raiseBasisChanged(row, person);
          const lower = Boolean(now && !otherBasis && typed > 0 && typed < Number(now.amount));
          const problems = errors[row.key];
          return <li key={row.key} aria-label={name ? `Raise for ${name}` : `Raise ${index + 1}`} data-raise={row.key} className="min-w-0 space-y-2 p-3">
            <div className="grid min-w-0 grid-cols-[minmax(0,1fr)_auto] items-end gap-x-3 gap-y-2 sm:grid-cols-[minmax(0,1.6fr)_minmax(0,1fr)_minmax(0,1fr)_2.75rem]">
              <div className="col-span-2 min-w-0 sm:col-span-1"><Select label="Person" value={row.employee_id ? String(row.employee_id) : ''} aria-describedby={problems?.length ? `raise-problem-${row.key}` : undefined}
                onChange={event => {
                  const next = employees.find(employee => employee.id === Number(event.target.value));
                  onUpdate(row.key, { employee_id: next?.id, employee_name: undefined, wage_unit: next?.pay_now?.unit || 'hourly', wage_per: next?.pay_now?.per,
                    ...(raiseBasisChanged(row, next) ? { new_wage: '' } : {}) });
                }}>
                <option value="">Choose a person</option>
                {/* Sent before and no longer on the list: still shown by name. */}
                {row.employee_id && !listed.some(employee => employee.id === row.employee_id) && <option value={row.employee_id}>{name || 'Not on the list now'}</option>}
                {listed.map(employee => <option key={employee.id} value={employee.id}>{employee.name}</option>)}
              </Select></div>
              <div className="col-span-2 flex items-baseline justify-between gap-3 text-sm sm:col-span-1 sm:block sm:space-y-1.5">
                <p className="text-neutral-600 sm:text-xs sm:font-medium">Paid now</p>
                <p className="flex items-center font-medium tabular-nums text-neutral-900 sm:min-h-10 sm:pointer-coarse:min-h-11">{now ? raisePayText(now.amount, now.per) : '—'}</p>
              </div>
              <div className="col-span-2 min-w-0 sm:col-span-1"><Input label={raiseNewPayLabel(row.wage_per ?? (otherBasis ? undefined : now?.per))} inputMode="decimal" autoComplete="off" value={row.new_wage || ''} aria-describedby={problems?.length ? `raise-problem-${row.key}` : undefined}
                onChange={event => onUpdate(row.key, { new_wage: event.target.value, ...(now && !otherBasis ? { wage_unit: now.unit, wage_per: now.per } : {}) })} /></div>
              <Button type="button" variant="ghost" className="order-last min-h-11 justify-self-end px-3 sm:order-none" aria-label={`Remove the raise${name ? ` for ${name}` : ''}`}
                onClick={() => { move.current = 'add'; onRemove(row.key); }}><Trash2 className="h-4 w-4" aria-hidden /><span className="ml-2 sm:hidden">Remove</span></Button>
            {own
              ? <div className="col-span-2 flex flex-wrap items-end gap-3 sm:col-span-4">
                <div className="w-full sm:w-56"><Input label={name ? `Start date for ${name}` : 'Start date'} type="date" value={row.effective_date || ''} onChange={event => onUpdate(row.key, { effective_date: event.target.value || undefined })} /></div>
                <button type="button" className="min-h-11 text-sm font-semibold text-primary-800 underline" onClick={() => separate(row, false)}>Use the same date as everyone{start ? ` (${formatDate(start)})` : ''}</button>
              </div>
              : <button type="button" className="min-h-11 justify-self-start text-left text-sm font-semibold text-primary-800 underline sm:col-span-4" aria-label={`Different start date${name ? ` for ${name}` : ''}`} onClick={() => separate(row, true)}>Different start date</button>}
            </div>
            {row.note && <p className="break-words text-sm text-neutral-700">Note: {row.note}</p>}
            {otherBasis && person && !problems?.length && <p role="status" className="break-words text-sm text-warning-800">{raiseBasisText(row, person)}</p>}
            {lower && !problems?.length && <p role="status" className="text-sm text-warning-800">This is less than {name} is paid now ({formatCurrency(Number(now!.amount))}). Check it before you send.</p>}
            {Boolean(problems?.length) && <p id={`raise-problem-${row.key}`} role="alert" data-field-error className="text-sm text-danger-700">{problems.join(' ')}</p>}
          </li>;
        })}
      </ul>
    </>}
    <Button ref={addRef} type="button" variant="outline" onClick={() => { move.current = 'new'; onAdd(start); }}><Plus className="mr-1 h-4 w-4" aria-hidden />{rows.length ? 'Add another person' : 'Add a raise'}</Button>
    {rows.length > 0 && employees.some(person => person.pay_now === null) && <p className="text-sm text-neutral-600">Someone whose pay you give us each payday isn’t listed. Put their pay in with this payday’s entries.</p>}
  </section>;
}
