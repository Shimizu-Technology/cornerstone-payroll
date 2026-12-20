import { useEffect, useId, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';

// Lunch is the default and only break most companies offer (W-B). Short paid
// rest breaks are opt-in; the on-duty meal is an advanced option.
const options = [
  ['unpaid_meal', 'Lunch break (unpaid, 30+ min)', 'One button: workers clock out for lunch and back in.'],
  ['paid_rest', 'Short paid breaks (rest)', 'For businesses that track short breaks. Always paid.'],
  ['on_duty_meal', 'On-duty meal (advanced)', 'The worker eats while still on duty. Always paid.'],
] as const;

export type BreakType = typeof options[number][0];

// One offered break, as the server resolves it: a company-defined type
// (company_break_type_id set) or a built-in (id "built_in:<kind>").
export interface BreakOption {
  id: string;
  company_break_type_id: string | null;
  built_in_key: BreakType | null;
  name: string;
  kind: BreakType;
  paid: boolean;
  expected_minutes: number;
  minimum_unpaid_minutes: number | null;
}

export interface BreakSettings {
  rest_break_minutes: number;
  minimum_unpaid_meal_minutes: number;
  break_types: BreakType[];
  // Ask "I did no work" after lunch. Off by default.
  meal_relief_question?: boolean;
}
export interface BreakPolicy extends BreakSettings {
  version: number;
  long_rest_threshold_minutes: number;
  long_meal_threshold_minutes: number;
  break_options?: BreakOption[];
  // The company keeps its own list of break types.
  custom_break_types?: boolean;
}

// What a save of company break types sends: no id for a new type.
export interface BreakTypeDraft {
  id?: string;
  built_in_key?: BreakType | null;
  name: string;
  kind: BreakType;
  expected_minutes: number;
  minimum_unpaid_minutes: number | null;
}

interface Props {
  audience: 'staff' | 'client';
  value: BreakPolicy;
  disabled?: boolean;
  save: (changes: Partial<BreakSettings>, version: number) => Promise<void>;
  // Saves the company's own break types; without it the list editor is hidden.
  saveBreakTypes?: (types: BreakTypeDraft[], version: number) => Promise<void>;
  reload: () => void;
  onBusyChange?: (busy: boolean) => void;
}

const KIND_LABELS: Record<BreakType, string> = {
  unpaid_meal: 'Unpaid meal (30+ min)',
  paid_rest: 'Paid rest break',
  on_duty_meal: 'On-duty meal (paid)',
};

function describeOption(option: Pick<BreakOption, 'kind' | 'expected_minutes' | 'minimum_unpaid_minutes'>) {
  if (option.kind === 'unpaid_meal') return `Unpaid · at least ${option.minimum_unpaid_minutes ?? 30} min`;
  return `Paid · about ${option.expected_minutes} min`;
}

// The host owns company selection, authorization and the shared policy version.
export function BreakSettingsCard({ audience, value, disabled, save, saveBreakTypes, reload, onBusyChange }: Props) {
  const id = useId();
  const [rest, setRest] = useState(String(value.rest_break_minutes));
  const [meal, setMeal] = useState(String(value.minimum_unpaid_meal_minutes));
  const [types, setTypes] = useState(value.break_types);
  const [askRelief, setAskRelief] = useState(value.meal_relief_question === true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [saved, setSaved] = useState(false);
  const [editing, setEditing] = useState(false);
  const custom = value.custom_break_types === true;
  const restMax = Math.min(60, value.long_rest_threshold_minutes);
  const mealMax = Math.min(180, value.long_meal_threshold_minutes);
  const validRest = /^\d+$/.test(rest) && +rest >= 1 && +rest <= restMax;
  const validMeal = /^\d+$/.test(meal) && +meal >= 30 && +meal <= mealMax;
  const changes: Partial<BreakSettings> = {};
  if (!custom) {
    if (+rest !== value.rest_break_minutes) changes.rest_break_minutes = +rest;
    if (+meal !== value.minimum_unpaid_meal_minutes) changes.minimum_unpaid_meal_minutes = +meal;
    if (options.some(([key]) => types.includes(key) !== value.break_types.includes(key))) changes.break_types = types;
  }
  if (askRelief !== (value.meal_relief_question === true)) changes.meal_relief_question = askRelief;
  const dirty = Object.keys(changes).length > 0;
  const canSave = !disabled && !saving && (custom || (validRest && validMeal)) && dirty;
  useEffect(() => {
    onBusyChange?.(dirty || saving || editing);
    return () => onBusyChange?.(false);
  }, [dirty, saving, editing, onBusyChange]);

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (!canSave) return;
    setSaving(true);
    setError('');
    try {
      await save(changes, value.version);
      setSaved(true);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not save break settings. Try again.');
    } finally {
      setSaving(false);
    }
  }

  const shownMinimum = validMeal ? +meal : value.minimum_unpaid_meal_minutes;
  const offered = value.break_options ?? [];
  // Company break types carry their own minimum; the legacy one applies only to built-ins.
  const unpaidOffered = offered.filter((option) => option.kind === 'unpaid_meal');
  const minimumPhrase = custom
    ? `the break’s configured minimum${unpaidOffered.length > 0
      ? ` (${unpaidOffered.map((option) => `${option.name}: ${option.minimum_unpaid_minutes ?? 30} min`).join(', ')})`
      : ''}`
    : `${shownMinimum} minutes`;

  return (
    <div className="space-y-4 rounded-xl border border-neutral-200 p-4">
      <form aria-labelledby={id} onSubmit={submit} onChange={() => setSaved(false)} className="space-y-4">
        <div>
          <h3 id={id} className="font-semibold text-neutral-900">Breaks and lunch</h3>
          <p className="text-sm text-neutral-600">
            Choose the breaks {audience === 'staff' ? 'this company offers' : 'you offer'} on the kiosk and phone clock. Changes apply to new breaks.
          </p>
        </div>
        <fieldset disabled={disabled || saving} className="space-y-3">
          <legend className="sr-only">Offered breaks and lengths</legend>
          {custom ? (
            <ul aria-label="Offered breaks" className="divide-y divide-neutral-100 rounded-lg border border-neutral-200">
              {offered.map((option) => (
                <li key={option.id} className="flex min-h-11 items-center justify-between gap-3 px-3 py-2 text-sm">
                  <span className="font-medium text-neutral-900">{option.name}</span>
                  <span className="text-neutral-600">{describeOption(option)}</span>
                </li>
              ))}
            </ul>
          ) : (
            <>
              <div className="space-y-1">
                {options.map(([key, label, hint]) => (
                  <label key={key} className="flex min-h-11 items-start gap-3 py-1 text-sm">
                    <input type="checkbox" className="mt-0.5 size-5 shrink-0" checked={types.includes(key)}
                      onChange={(event) => setTypes(event.target.checked ? [...types, key] : types.filter((type) => type !== key))} />
                    <span>
                      <span className="block font-medium text-neutral-900">{label}</span>
                      <span className="block text-xs text-neutral-600">{hint}</span>
                    </span>
                  </label>
                ))}
              </div>
              <div className="grid gap-4 sm:grid-cols-2">
                <div>
                  <label htmlFor={id + '-meal'} className="text-sm font-medium">Minimum unpaid lunch (minutes)</label>
                  <Input id={id + '-meal'} type="number" inputMode="numeric" min={30} max={mealMax} required value={meal}
                    aria-invalid={!validMeal} aria-describedby={id + '-meal-help'} onChange={(event) => setMeal(event.target.value)} />
                  <p id={id + '-meal-help'} className={validMeal ? 'text-xs text-neutral-600' : 'text-xs text-danger-700'}>
                    Enter 30–{mealMax} whole minutes. The minimum can never be less than 30.
                  </p>
                </div>
                <div>
                  <label htmlFor={id + '-rest'} className="text-sm font-medium">Paid rest length (minutes)</label>
                  <Input id={id + '-rest'} type="number" inputMode="numeric" min={1} max={restMax} required value={rest}
                    aria-invalid={!validRest} aria-describedby={id + '-rest-help'} onChange={(event) => setRest(event.target.value)} />
                  <p id={id + '-rest-help'} className={validRest ? 'text-xs text-neutral-600' : 'text-xs text-danger-700'}>
                    Enter 1–{restMax} whole minutes. Rest breaks are always paid.
                  </p>
                </div>
              </div>
            </>
          )}
          <label className="flex min-h-11 items-start gap-3 rounded-lg border border-neutral-200 p-3 text-sm">
            <input type="checkbox" className="mt-0.5 size-5 shrink-0" checked={askRelief}
              aria-describedby={id + '-relief-help'} onChange={(event) => setAskRelief(event.target.checked)} />
            <span>
              <span className="block font-medium text-neutral-900">Ask “I did no work” after lunch</span>
              <span id={id + '-relief-help'} className="block text-xs text-neutral-600">
                {askRelief
                  ? 'Workers answer after each lunch. A lunch is unpaid only when they confirm they did no work.'
                  : 'Off: lunches that meet the minimum count as unpaid. Workers can still report that they worked during lunch, and a manager marks it paid.'}
              </span>
            </span>
          </label>
        </fieldset>
        <div aria-live="polite" className="space-y-1 rounded-lg bg-neutral-50 p-3 text-sm text-neutral-800">
          <h4 className="font-semibold">How breaks are paid under federal and Guam rules</h4>
          <p>Short breaks of about 5 to 20 minutes must be paid (federal rule, 29 CFR 785.18). Rest breaks and on-duty meals are always paid.</p>
          <p>Any unpaid break needs a minimum of at least 30 minutes (29 CFR 785.19). A break ended before its minimum is paid automatically.</p>
          {askRelief ? (
            <p>Lunch is unpaid only if the worker confirms they were completely off duty and did no work for the entire break,
              lasting at least {minimumPhrase}. Shorter lunches, any work, or no answer mean the whole break is paid.</p>
          ) : (
            <p>A lunch of at least {minimumPhrase} counts as unpaid with no question asked. If a worker says they worked during lunch, it goes to their manager to mark paid.</p>
          )}
          <p>A rest break over {value.long_rest_threshold_minutes} minutes or a meal over {value.long_meal_threshold_minutes} minutes counts as a long break. It stays paid until a manager reviews it.</p>
        </div>
        <Button type="submit" disabled={!canSave} loading={saving}>Save break settings</Button>
        <div aria-live="polite" className="min-h-5 text-sm">
          {saved && 'Break settings saved.'}
          {error && <div role="alert" className="text-danger-700">{error} <Button type="button" variant="outline" onClick={reload}>Reload settings</Button></div>}
        </div>
      </form>
      {saveBreakTypes && (
        <BreakTypesEditor
          value={value}
          disabled={disabled || saving || dirty}
          editing={editing}
          setEditing={setEditing}
          save={saveBreakTypes}
          reload={reload}
        />
      )}
    </div>
  );
}

interface DraftRow {
  key: string;
  id?: string;
  built_in_key: BreakType | null;
  name: string;
  kind: BreakType;
  expected: string;
  minimum: string;
  persisted: boolean;
}

function toRows(options: BreakOption[]): DraftRow[] {
  return options.map((option) => ({
    key: option.id,
    id: option.company_break_type_id ?? undefined,
    built_in_key: option.built_in_key,
    name: option.name,
    kind: option.kind,
    expected: String(option.expected_minutes),
    minimum: option.minimum_unpaid_minutes == null ? '' : String(option.minimum_unpaid_minutes),
    persisted: option.company_break_type_id != null,
  }));
}

// Why a row can't be saved, in plain words, or ''.
function rowProblem(row: DraftRow, value: Pick<BreakPolicy, 'long_rest_threshold_minutes' | 'long_meal_threshold_minutes'>): string {
  const name = row.name.trim();
  if (!name) return 'Give this break a name.';
  if (name.length > 80) return 'Keep the name to 80 characters.';
  if (!/^\d+$/.test(row.expected) || +row.expected < 1 || +row.expected > 180) return 'Enter its length as 1–180 whole minutes.';
  if (row.kind === 'unpaid_meal') {
    if (!/^\d+$/.test(row.minimum) || +row.minimum < 30) {
      return 'An unpaid break needs a minimum of at least 30 minutes. Shorter breaks must be paid.';
    }
    if (+row.minimum > value.long_meal_threshold_minutes) return `The unpaid minimum can be at most ${value.long_meal_threshold_minutes} minutes.`;
    if (+row.expected < +row.minimum) return 'The length can’t be shorter than the unpaid minimum.';
  }
  if (row.kind === 'paid_rest' && +row.expected > value.long_rest_threshold_minutes) {
    return `A paid rest break can be at most ${value.long_rest_threshold_minutes} minutes.`;
  }
  return '';
}

function BreakTypesEditor({ value, disabled, editing, setEditing, save, reload }: {
  value: BreakPolicy;
  disabled?: boolean;
  editing: boolean;
  setEditing: (editing: boolean) => void;
  save: (types: BreakTypeDraft[], version: number) => Promise<void>;
  reload: () => void;
}) {
  const id = useId();
  const [rows, setRows] = useState<DraftRow[]>([]);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [saved, setSaved] = useState(false);
  const [counter, setCounter] = useState(0);
  const problems = rows.map((row) => rowProblem(row, value));
  const names = rows.map((row) => row.name.trim().toLowerCase());
  const duplicate = names.some((name, index) => name && names.indexOf(name) !== index);
  const locked = saving || disabled === true;
  const canSave = editing && !locked && rows.length > 0 && rows.length <= 10 && problems.every((problem) => !problem) && !duplicate;

  function start() {
    setRows(toRows(value.break_options ?? []));
    setSaved(false);
    setError('');
    setEditing(true);
  }

  function update(index: number, patch: Partial<DraftRow>) {
    setRows((current) => current.map((row, at) => (at === index ? { ...row, ...patch } : row)));
  }

  function add() {
    setCounter((value) => value + 1);
    setRows((current) => [...current, {
      key: `new-${counter}`, built_in_key: null, name: '', kind: 'paid_rest', expected: '10', minimum: '', persisted: false,
    }]);
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (!canSave || disabled) return;
    setSaving(true);
    setError('');
    try {
      await save(rows.map((row) => ({
        ...(row.id ? { id: row.id } : {}),
        // A built-in key only goes back with the kind it names.
        ...(row.built_in_key && !row.id && row.built_in_key === row.kind ? { built_in_key: row.built_in_key } : {}),
        name: row.name.trim(),
        kind: row.kind,
        expected_minutes: +row.expected,
        minimum_unpaid_minutes: row.kind === 'unpaid_meal' ? +row.minimum : null,
      })), value.version);
      setSaved(true);
      setEditing(false);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : 'Could not save break types. Try again.');
    } finally {
      setSaving(false);
    }
  }

  if (!editing) {
    return (
      <section aria-labelledby={id} className="space-y-2 border-t border-neutral-200 pt-4">
        <h4 id={id} className="text-sm font-semibold text-neutral-900">Your own break types</h4>
        <p className="text-sm text-neutral-600">
          Name the breaks workers see, for example “Dinner” or “Smoke break (paid)”. Each break is paid or unpaid; unpaid needs a 30-minute minimum.
        </p>
        <Button type="button" variant="outline" disabled={disabled} onClick={start}>
          {value.custom_break_types ? 'Edit break types' : 'Customize break types'}
        </Button>
        {saved && <p aria-live="polite" className="text-sm">Break types saved.</p>}
      </section>
    );
  }

  return (
    <form aria-labelledby={id} onSubmit={submit} className="space-y-3 border-t border-neutral-200 pt-4">
      <h4 id={id} className="text-sm font-semibold text-neutral-900">Your own break types</h4>
      {/* Nothing changes while a save is pending or the editor is disabled. */}
      <fieldset disabled={locked} className="space-y-3">
        <legend className="sr-only">Break types</legend>
        <ul className="space-y-3">
          {rows.map((row, index) => {
            const rowId = `${id}-${row.key}`;
            const problem = problems[index];
            return (
              <li key={row.key} className="space-y-2 rounded-lg border border-neutral-200 p-3">
                <div className="grid items-end gap-3 sm:grid-cols-[1.8fr_1.9fr_1fr_1fr]">
                  <div>
                    <label htmlFor={rowId + '-name'} className="text-sm font-medium">Name</label>
                    <Input id={rowId + '-name'} value={row.name} maxLength={80} onChange={(event) => update(index, { name: event.target.value })} />
                  </div>
                  <div>
                    <label htmlFor={rowId + '-kind'} className="text-sm font-medium">Paid or unpaid</label>
                    <select id={rowId + '-kind'} value={row.kind} disabled={row.persisted}
                      className="block min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-sm sm:min-h-10"
                      onChange={(event) => {
                        const kind = event.target.value as BreakType;
                        // A built-in keeps its kind, so a changed kind makes this the company's own break.
                        update(index, {
                          kind, built_in_key: null, minimum: kind === 'unpaid_meal' ? (row.minimum || '30') : '',
                          expected: kind === 'unpaid_meal' && +row.expected < 30 ? '30' : row.expected,
                        });
                      }}>
                      {(Object.keys(KIND_LABELS) as BreakType[]).map((kind) => <option key={kind} value={kind}>{KIND_LABELS[kind]}</option>)}
                    </select>
                  </div>
                  <div>
                    <label htmlFor={rowId + '-expected'} className="text-sm font-medium">Length (min)</label>
                    <Input id={rowId + '-expected'} type="number" inputMode="numeric" min={1} max={180} value={row.expected}
                      onChange={(event) => update(index, { expected: event.target.value })} />
                  </div>
                  {row.kind === 'unpaid_meal' ? (
                    <div>
                      <label htmlFor={rowId + '-minimum'} className="text-sm font-medium">Unpaid minimum (min)</label>
                      <Input id={rowId + '-minimum'} type="number" inputMode="numeric" min={30} max={value.long_meal_threshold_minutes} value={row.minimum}
                        onChange={(event) => update(index, { minimum: event.target.value })} />
                    </div>
                  ) : <p className="self-end pb-2 text-xs text-neutral-600">Always paid</p>}
                </div>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <p className={problem ? 'text-xs text-danger-700' : 'text-xs text-neutral-600'} role={problem ? 'alert' : undefined}>
                    {problem || (row.persisted ? 'Paid or unpaid can’t change once saved; archive it and add a new break instead.' : '')}
                  </p>
                  <Button type="button" variant="ghost" size="sm" onClick={() => setRows((current) => current.filter((_, at) => at !== index))}>
                    {row.persisted ? 'Archive' : 'Remove'} {row.name.trim() || 'break'}
                  </Button>
                </div>
              </li>
            );
          })}
        </ul>
        {duplicate && <p role="alert" className="text-sm text-danger-700">Each break needs its own name.</p>}
        {rows.length === 0 && <p role="alert" className="text-sm text-danger-700">Offer at least one break.</p>}
        <div className="flex flex-wrap gap-2">
          <Button type="button" variant="outline" onClick={add} disabled={rows.length >= 10}>Add a break</Button>
          <Button type="submit" disabled={!canSave} loading={saving}>Save break types</Button>
          <Button type="button" variant="ghost" onClick={() => { setEditing(false); setError(''); }}>Cancel</Button>
        </div>
      </fieldset>
      {error && <div role="alert" className="text-sm text-danger-700">{error} <Button type="button" variant="outline" onClick={reload}>Reload settings</Button></div>}
    </form>
  );
}
