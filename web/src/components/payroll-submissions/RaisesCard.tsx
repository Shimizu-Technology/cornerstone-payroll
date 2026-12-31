import { useEffect, useId, useLayoutEffect, useRef, useState, type KeyboardEvent, type ReactElement } from 'react';
import { Plus, Search } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatCurrency } from '@/lib/utils';
import { formatDate } from '@/lib/display-date';
import { badPay, blankRaise, nameParts, nameRank, raiseBasisChanged, raiseBasisText, raiseNewPayLabel, raisePayText } from '@/lib/raisePay';
import { byShownName, type ChangeRow, type PickerEmployee } from '@/services/payrollSubmissions';

export type RaiseRow = ChangeRow & { key: string };
/** Open the list on one raise's pay box. seq grows with every press, so the same one can be asked for again. */
export type RaiseJump = { key: string; seq: number };

/** One line of the list: a person with a pay box, and their raise if they have one. */
type Line = { id: string; name: string; person?: PickerEmployee; row?: RaiseRow };

// "Ken20.50": the pay typed on after the name, still in the search.
const TYPED_AMOUNT = /\s*\$?(?:\d[\d,.]*|\.\d+)\s*$/;
const wordsOf = (text: string): string[] => text.trim().toLowerCase().split(/\s+/).filter(Boolean);

// The date most of the raises already share, so an update opens the way it was sent.
function sharedStart(rows: RaiseRow[], fallback: string): string {
  const counts = new Map<string, number>();
  rows.forEach(row => { const date = row.effective_date || fallback; counts.set(date, (counts.get(date) || 0) + 1); });
  return [...counts].sort((a, b) => b[1] - a[1])[0]?.[0] || fallback;
}

/**
 * Everyone getting new pay this payday. Open, it's every person with what
 * they're paid now and an empty box for the new pay: type, press Tab or Enter,
 * and the next box is ready. From a list of names: search, Enter, pay, Enter,
 * and the search is ready for the next name. Folded, it's only the people with a raise. One
 * start date for all, with a different one for anybody who needs it. Each
 * raise is one wage_change row, as before.
 */
export function RaisesCard({ rows, employees, employeeState, defaultStart, firm, errors, problemWith, jump, onAdd, onUpdate, onRemove }: {
  rows: RaiseRow[]; employees: PickerEmployee[]; employeeState: 'loading' | 'ready' | 'error';
  /** The first day of the pay period. */
  defaultStart: string; firm: string;
  /** What's wrong with a row, by its key, shown beside that person. */
  errors: Record<string, string[]>;
  /** Why a raise can't be sent as it is, or null. Shown once the list is folded. */
  problemWith: (row: RaiseRow) => string | null;
  jump?: RaiseJump;
  onAdd: (raise: Partial<ChangeRow>) => void; onUpdate: (key: string, patch: Partial<ChangeRow>) => void; onRemove: (key: string) => void;
}): ReactElement {
  const [start, setStart] = useState(() => sharedStart(rows, defaultStart));
  const [ownDate, setOwnDate] = useState<ReadonlySet<string>>(() => new Set(rows.filter(row => (row.effective_date || defaultStart) !== sharedStart(rows, defaultStart)).map(row => row.key)));
  const [open, setOpen] = useState(false);
  const [search, setSearch] = useState('');
  // Only the people who had a pay typed when "Show them" was pressed, so
  // emptying a box doesn't take its line away.
  const [only, setOnly] = useState<ReadonlySet<string> | null>(null);
  // The line whose pay is being typed: nothing is said about it until they leave the box.
  const [typing, setTyping] = useState<string | null>(null);
  const searchHint = useId();
  const searchEntered = useRef(false);
  const sectionRef = useRef<HTMLElement>(null);
  const move = useRef<'search' | 'heading' | 'list' | { row: string } | null>(null);

  // Drawn open at once, with nobody hidden by a search, so a problem or the
  // box somebody asked for is on the page before focus goes looking for it.
  const [seen, setSeen] = useState<{ errors: typeof errors; jump?: RaiseJump }>({ errors: {}, jump: undefined });
  // Not before everyone is loaded: the rest of the list arriving would move the box.
  const due = employeeState === 'loading' ? seen.jump : jump;
  if (seen.errors !== errors || seen.jump !== due) {
    setSeen({ errors, jump: due });
    if (Object.keys(errors).length || (due && seen.jump !== due)) { setOpen(true); setSearch(''); setOnly(null); }
  }
  useEffect(() => { if (due) focusPay(due.key); }, [due]);
  function focusPay(key: string): void {
    const box = sectionRef.current?.querySelector<HTMLInputElement>(`[data-raise="${key}"] input[data-new-pay]`);
    box?.scrollIntoView?.({ block: 'center' });
    box?.focus({ preventScroll: true });
    box?.select();
  }
  // As the change lands, not after: a press just before an earlier render's
  // effects had run would lose its move before the box was on the page.
  useLayoutEffect(() => {
    const to = move.current;
    move.current = null;
    if (to === 'search') sectionRef.current?.querySelector<HTMLInputElement>('input[type="search"]')?.focus();
    else if (to === 'heading') sectionRef.current?.querySelector<HTMLElement>('h4')?.focus();
    else if (to === 'list') sectionRef.current?.querySelector('[data-raise-list]')?.scrollIntoView?.({ block: 'nearest' });
    else if (to) focusPay(to.row);
  });

  // Pay set each payday has no one amount to raise; the server says so with null.
  const listed = employees.filter(person => person.pay_now !== null).sort(byShownName);
  const rowOf = new Map<number, RaiseRow>();
  rows.forEach(row => { if (row.employee_id && !rowOf.has(row.employee_id)) rowOf.set(row.employee_id, row); });
  // Sent before and no longer on the list, or listed twice: still here by name.
  const others = rows.filter(row => !listed.some(person => rowOf.get(person.id) === row));
  // One list by name, whether or not they're still on the employee list.
  const lines: Line[] = [
    ...others.map(row => {
      const person = employees.find(employee => employee.id === row.employee_id);
      return { id: row.employee_id && rowOf.get(row.employee_id) === row ? String(row.employee_id) : row.key, name: person?.name || row.employee_name || 'Someone not on the list now', person, row };
    }),
    ...listed.map(person => ({ id: String(person.id), name: person.name, person, row: rowOf.get(person.id) })),
  ].sort(byShownName);
  const raises = lines.filter((line): line is Line & { row: RaiseRow } => Boolean(line.row && !blankRaise(line.row)));
  // A pay typed into the search by mistake doesn't lose the person it's for.
  const found = (text: string) => (line: Line): boolean => wordsOf(text).every(word => line.name.toLowerCase().includes(word));
  const amountInSearch = TYPED_AMOUNT.test(search) && !lines.some(found(search));
  const nameOnly = search.replace(TYPED_AMOUNT, '').trim();
  const typedName = amountInSearch && nameOnly ? nameOnly : search;
  const wanted = wordsOf(typedName);
  const matches = found(typedName);
  // The closest match first, so Enter goes to the person they mean.
  const shown = only ? lines.filter(line => only.has(line.id))
    : wanted.length ? lines.filter(matches).sort((a, b) => nameRank(a.name, typedName, a.person?.first_name) - nameRank(b.name, typedName, b.person?.first_name)) : lines;
  const hidden = raises.filter(line => !matches(line)).length;

  const moveAll = (date: string): void => {
    setStart(date);
    rows.filter(row => !ownDate.has(row.key)).forEach(row => onUpdate(row.key, { effective_date: date || undefined }));
  };
  const separate = (row: RaiseRow, on: boolean): void => {
    setOwnDate(keys => { const next = new Set(keys); if (on) next.add(row.key); else next.delete(row.key); return next; });
    if (!on) onUpdate(row.key, { effective_date: start || undefined });
  };
  const type = ({ id, person, row }: Line, text: string): void => {
    setTyping(id);
    const now = person?.pay_now;
    if (!row) {
      if (person && text) onAdd({ employee_id: person.id, new_wage: text, effective_date: start || undefined, wage_unit: now?.unit || 'hourly', wage_per: now?.per });
      return;
    }
    // Their pay was set up differently after this was sent: the amount keeps
    // what it was for, and an emptied box starts over as a new raise.
    const otherBasis = raiseBasisChanged(row, person);
    if (otherBasis && !text.trim()) { onRemove(row.key); return; }
    onUpdate(row.key, { new_wage: text, ...(now && !otherBasis ? { wage_unit: now.unit, wage_per: now.per } : {}) });
  };
  const boxes = (): HTMLInputElement[] => Array.from(sectionRef.current?.querySelectorAll<HTMLInputElement>('input[data-new-pay]') || []);
  // Enter goes on to the next box, or back to the search that found this
  // person, and never sends the form. A pay that isn't a number stays put.
  const next = (event: KeyboardEvent<HTMLInputElement>): void => {
    if (event.key !== 'Enter') return;
    event.preventDefault();
    if (badPay(event.currentTarget.value)) { setTyping(null); event.currentTarget.select(); return; }
    if (wanted.length) { setSearch(''); move.current = 'search'; return; }
    const list = boxes();
    const to = list[list.indexOf(event.currentTarget) + 1]
      ?? sectionRef.current?.querySelector<HTMLButtonElement>('button[data-raises-done]');
    to?.focus();
    if (to instanceof HTMLInputElement) to.select();
  };
  // Enter in the search: to the closest person's pay box. With nobody by that
  // name, what's typed is selected, so the next name replaces it.
  const choose = (event: KeyboardEvent<HTMLInputElement>): void => {
    searchEntered.current = false;
    if (event.key !== 'Enter') return;
    event.preventDefault();
    const box = boxes()[0] ?? event.currentTarget;
    if (box !== event.currentTarget && typedName !== search) setSearch(typedName);
    box.focus();
    box.select();
  };
  const openOn = (to: 'search' | { row: string }): void => { setSearch(''); setOnly(null); setOpen(true); move.current = to; };
  // Opened before everyone is loaded, the list would grow and push what's under it.
  const loading = employeeState === 'loading' && !employees.length;
  const link = 'inline-flex min-h-11 items-center text-left text-sm font-semibold text-primary-800 underline disabled:opacity-60';

  const startDate = <div className="sm:max-w-xs"><Input label="Raises start on" type="date" value={start} onChange={event => moveAll(event.target.value)}
    helperText={start === defaultStart ? 'The first day of this pay period.' : 'Not the first day of this pay period.'} /></div>;

  return <section ref={sectionRef} aria-labelledby="raises-title" className="min-w-0 space-y-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
    <div>
      <h4 id="raises-title" tabIndex={-1} className="font-semibold text-neutral-900 focus:outline-none">Raises</h4>
      <p className="text-sm text-neutral-600">{open ? 'Type the new pay beside each person getting a raise. Leave the rest empty.' : `${firm} checks each raise before anyone’s pay changes.`}</p>
    </div>
    {open ? <>
      {startDate}
      <div className="space-y-1">
        <div className="relative">
          <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-neutral-500" aria-hidden />
          {/* Going back to it selects the last name, ready to type over; the click that got there must not undo that. */}
          <Input type="search" aria-label="Search people" aria-describedby={searchHint} placeholder="Search people" autoComplete="off" className="pl-9" value={search} onChange={event => { setSearch(event.target.value); setOnly(null); }}
            onFocus={event => { event.currentTarget.select(); searchEntered.current = true; }}
            onClick={event => { const box = event.currentTarget; if (searchEntered.current && box.selectionStart === box.selectionEnd) box.select(); searchEntered.current = false; }}
            onKeyDown={choose} />
        </div>
        {/* A phone's number pad has no Enter. */}
        <p id={searchHint} aria-live="polite" className={`text-sm text-neutral-600 ${amountInSearch ? '' : 'pointer-coarse:hidden'}`}>{amountInSearch ? 'Type the new pay in the box beside their name.' : 'Enter goes to their pay, then back here for the next name.'}</p>
      </div>
      <div data-raise-list className="scroll-mt-24 overflow-clip rounded-lg border border-neutral-200 bg-white">
        <div aria-hidden className="flex justify-between gap-3 border-b border-neutral-200 px-3 py-2 text-xs font-medium text-neutral-600"><span>Person and pay now</span><span className="w-32 sm:w-40">New pay ($)</span></div>
        {employeeState === 'loading' && !listed.length ? <p className="p-3 text-sm text-neutral-600">Loading employees…</p>
          : <ul aria-label="Everyone’s pay" className="divide-y divide-neutral-200">
            {shown.map(line => {
              const { row, person, name } = line;
              const now = person?.pay_now;
              const typed = Number((row?.new_wage || '').replace(/[$,\s]/g, ''));
              const otherBasis = Boolean(row && raiseBasisChanged(row, person));
              const lower = Boolean(now && !otherBasis && typed > 0 && typed < Number(now.amount));
              const problems = row ? errors[row.key] : undefined;
              // Said on leaving the box; the full words come with Send and once the list is folded.
              const boxId = `${searchHint}-pay-${line.id}`;
              const bad = badPay(row?.new_wage) && typing !== line.id && !problems?.length && !otherBasis;
              return <li key={line.id} data-raise={row?.key} data-person={person?.id} className="min-w-0 px-3 py-2">
                <div className="flex min-w-0 items-center justify-between gap-3">
                  <div className="relative min-w-0 flex-1">
                    {/* Pressing the name, or the line under it, goes to their pay box. */}
                    <p className={`break-words text-sm text-neutral-950 ${wanted.length ? '' : 'font-medium'}`}><label htmlFor={boxId} className="cursor-pointer after:absolute after:inset-0">{wanted.length ? nameParts(name, wanted).map((part, index) => part.found ? <strong key={index} className="font-bold">{part.text}</strong> : part.text) : name}</label></p>
                    {/* Said on the line that's already there, so typing never moves the next box. */}
                    {bad ? <p id={`raise-problem-${row!.key}`} role="alert" className="text-sm font-medium text-danger-700">Not a number</p>
                    : <p className="text-sm tabular-nums text-neutral-600">{now ? raisePayText(now.amount, now.per) : person ? 'Pay not shown' : 'Not on the employee list now'}
                      {lower && <span className="font-medium text-warning-800"> · less than now</span>}
                      {row && ownDate.has(row.key) && !blankRaise(row) && row.effective_date && <span> · starts {formatDate(row.effective_date)}</span>}
                    </p>}
                  </div>
                  <div className="w-32 shrink-0 sm:w-40"><Input id={boxId} data-new-pay aria-label={raiseNewPayLabel(row?.wage_per ?? (otherBasis ? undefined : now?.per), name)} inputMode="decimal" autoComplete="off" enterKeyHint="next" className="scroll-mb-[calc(6rem+var(--send-bar,0px))] scroll-mt-24"
                    value={row?.new_wage || ''} aria-invalid={problems?.length || bad ? 'true' : 'false'} aria-describedby={row && (problems?.length || otherBasis || bad) ? `raise-problem-${row.key}` : undefined}
                    onKeyDown={next} onBlur={() => setTyping(null)} onChange={event => type(line, event.target.value)} /></div>
                </div>
                {row && (Boolean(problems?.length) || otherBasis) && <div className="flex flex-col items-start pt-1 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
                  {problems?.length ? <p id={`raise-problem-${row.key}`} role="alert" data-field-error className="text-sm text-danger-700">{problems.join(' ')}</p>
                    : <p id={`raise-problem-${row.key}`} role="status" className="break-words text-sm text-warning-800">{raiseBasisText(row, person!)}</p>}
                  {/* Only where emptying the box isn't the clear way out. */}
                  {(otherBasis || others.includes(row)) && <button type="button" className={`${link} shrink-0`} aria-label={`Remove the raise for ${name}`} onClick={() => { move.current = 'heading'; onRemove(row.key); }}>Remove</button>}
                </div>}
              </li>;
            })}
            {!shown.length && <li className="p-3 text-sm text-neutral-600">{lines.length ? `No one named “${search.trim()}”.` : 'No one to list yet.'}</li>}
          </ul>}
        {/* Above the form's own bar when an update has one. */}
        <div className="sticky bottom-[var(--send-bar,0px)] flex min-h-16 items-center gap-3 border-t border-neutral-200 bg-white p-3">
          {/* A raise typed before a search still counts, so say it's there. */}
          <p role="status" className="min-w-0 text-sm text-neutral-700">{raises.length ? `${raises.length} ${raises.length === 1 ? 'raise' : 'raises'}` : 'No raises yet'}{hidden ? <span className="max-sm:sr-only">{` (${hidden} not shown by this search)`}</span> : ''}</p>
          {(raises.length > 0 || only) && <button type="button" className={`${link} shrink-0`} onClick={() => { setOnly(only ? null : new Set(raises.map(line => line.id))); setSearch(''); move.current = 'list'; }}>{only ? 'Show everyone' : raises.length === 1 ? 'Show it' : 'Show them'}</button>}
          <Button type="button" data-raises-done aria-label="Done with raises" className="ml-auto shrink-0" onClick={() => { setSearch(''); setOnly(null); setOpen(false); move.current = 'heading'; }}>Done</Button>
        </div>
      </div>
      {employees.some(person => person.pay_now === null) && <p className="text-sm text-neutral-600">Someone whose pay you give us each payday isn’t listed. Put their pay in with this payday’s entries.</p>}
    </> : <>
      {raises.length > 0 && <>
        {startDate}
        <ul aria-label="Raises" className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
          {raises.map(({ row, person, name }) => {
            const now = person?.pay_now;
            const own = ownDate.has(row.key);
            const amount = Number((row.new_wage || '').replace(/[$,\s]/g, ''));
            const otherBasis = raiseBasisChanged(row, person);
            const lower = Boolean(now && !otherBasis && amount > 0 && amount < Number(now.amount));
            const problem = errors[row.key]?.join(' ') || problemWith(row);
            const per = row.wage_per ?? (otherBasis ? undefined : now?.per);
            return <li key={row.key} aria-label={`Raise for ${name}`} data-raise={row.key} className="min-w-0 px-3 py-2">
              <div className="flex min-w-0 flex-wrap items-center justify-between gap-x-4">
                {/* A full line on phones: their pay now loads late, and must not push the buttons down when it does. */}
                <div className="w-full min-w-0 sm:w-auto">
                  <p className="break-words text-sm font-medium text-neutral-950">{name}</p>
                  <p className="text-sm tabular-nums text-neutral-700">{now && !otherBasis ? `${formatCurrency(Number(now.amount))} → ` : ''}<span className="font-semibold text-neutral-950">{amount > 0 ? raisePayText(amount, per) : `“${row.new_wage}”`}</span></p>
                </div>
                <div className="flex gap-5">
                  <button type="button" className={link} disabled={loading} aria-label={`Change the raise for ${name}`} onClick={() => openOn({ row: row.key })}>Change</button>
                  <button type="button" className={link} aria-label={`Remove the raise for ${name}`} onClick={() => { move.current = 'heading'; onRemove(row.key); }}>Remove</button>
                </div>
              </div>
              {row.note && <p className="break-words text-sm text-neutral-700">Note: {row.note}</p>}
              {problem ? <p role="status" className="break-words text-sm text-danger-700">{problem}</p>
                : otherBasis && person ? <p role="status" className="break-words text-sm text-warning-800">{raiseBasisText(row, person)}</p>
                : lower && <p role="status" className="text-sm text-warning-800">This is less than {name} is paid now ({formatCurrency(Number(now!.amount))}). Check it before you send.</p>}
              {own
                ? <div className="flex flex-wrap items-end gap-x-3 py-1">
                  <div className="w-full sm:w-56"><Input label={`Start date for ${name}`} type="date" value={row.effective_date || ''} onChange={event => onUpdate(row.key, { effective_date: event.target.value || undefined })} /></div>
                  <button type="button" className={link} onClick={() => separate(row, false)}>Use the same date as everyone{start ? ` (${formatDate(start)})` : ''}</button>
                </div>
                : <button type="button" className={link} aria-label={`Different start date for ${name}`} onClick={() => separate(row, true)}>Different start date</button>}
            </li>;
          })}
        </ul>
      </>}
      <Button type="button" variant="outline" disabled={loading} onClick={() => openOn('search')}><Plus className="mr-1 h-4 w-4" aria-hidden />{loading ? 'Loading people…' : raises.length ? 'Add more raises' : 'Add raises'}</Button>
    </>}
  </section>;
}
