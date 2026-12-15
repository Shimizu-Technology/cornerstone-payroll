import { useEffect, useId, useState, type FormEvent } from 'react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';

const options = [
  ['paid_rest', 'Rest break'],
  ['unpaid_meal', 'Lunch break'],
  ['on_duty_meal', 'On-duty meal'],
] as const;

export type BreakType = typeof options[number][0];
export interface BreakSettings {
  rest_break_minutes: number;
  minimum_unpaid_meal_minutes: number;
  break_types: BreakType[];
}
export interface BreakPolicy extends BreakSettings {
  version: number;
  long_rest_threshold_minutes: number;
  long_meal_threshold_minutes: number;
}

interface Props {
  audience: 'staff' | 'client';
  value: BreakPolicy;
  disabled?: boolean;
  save: (changes: Partial<BreakSettings>, version: number) => Promise<void>;
  reload: () => void;
  onBusyChange?: (busy: boolean) => void;
}

// The host owns company selection, authorization and the shared policy version.
export function BreakSettingsCard({ audience, value, disabled, save, reload, onBusyChange }: Props) {
  const id = useId();
  const [rest, setRest] = useState(String(value.rest_break_minutes));
  const [meal, setMeal] = useState(String(value.minimum_unpaid_meal_minutes));
  const [types, setTypes] = useState(value.break_types);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [saved, setSaved] = useState(false);
  const restMax = Math.min(60, value.long_rest_threshold_minutes);
  const mealMax = Math.min(180, value.long_meal_threshold_minutes);
  const validRest = /^\d+$/.test(rest) && +rest >= 1 && +rest <= restMax;
  const validMeal = /^\d+$/.test(meal) && +meal >= 30 && +meal <= mealMax;
  const changes: Partial<BreakSettings> = {};
  if (+rest !== value.rest_break_minutes) changes.rest_break_minutes = +rest;
  if (+meal !== value.minimum_unpaid_meal_minutes) changes.minimum_unpaid_meal_minutes = +meal;
  if (options.some(([key]) => types.includes(key) !== value.break_types.includes(key))) changes.break_types = types;
  const dirty = Object.keys(changes).length > 0;
  const canSave = !disabled && !saving && validRest && validMeal && dirty;
  useEffect(() => {
    onBusyChange?.(dirty || saving);
    return () => onBusyChange?.(false);
  }, [dirty, saving, onBusyChange]);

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

  return (
    <form aria-labelledby={id} onSubmit={submit} onChange={() => setSaved(false)} className="space-y-4 rounded-xl border border-neutral-200 p-4">
      <div>
        <h3 id={id} className="font-semibold text-neutral-900">Break settings</h3>
        <p className="text-sm text-neutral-600">
          Choose the breaks {audience === 'staff' ? 'this company offers' : 'you offer'} on the kiosk and phone clock. Changes apply to new breaks.
        </p>
      </div>
      <fieldset disabled={disabled || saving} className="space-y-3">
        <legend className="sr-only">Offered breaks and lengths</legend>
        <div className="flex flex-wrap gap-x-5">
          {options.map(([key, label]) => (
            <label key={key} className="flex min-h-11 items-center gap-2 text-sm font-medium">
              <input type="checkbox" className="size-5" checked={types.includes(key)}
                onChange={(event) => setTypes(event.target.checked ? [...types, key] : types.filter((type) => type !== key))} />
              {label}
            </label>
          ))}
        </div>
        <div className="grid gap-4 sm:grid-cols-2">
          <div>
            <label htmlFor={id + '-rest'} className="text-sm font-medium">Paid rest length (minutes)</label>
            <Input id={id + '-rest'} type="number" inputMode="numeric" min={1} max={restMax} required value={rest}
              aria-invalid={!validRest} aria-describedby={id + '-rest-help'} onChange={(event) => setRest(event.target.value)} />
            <p id={id + '-rest-help'} className={validRest ? 'text-xs text-neutral-600' : 'text-xs text-danger-700'}>
              Enter 1–{restMax} whole minutes. Rest breaks are always paid.
            </p>
          </div>
          <div>
            <label htmlFor={id + '-meal'} className="text-sm font-medium">Minimum unpaid lunch (minutes)</label>
            <Input id={id + '-meal'} type="number" inputMode="numeric" min={30} max={mealMax} required value={meal}
              aria-invalid={!validMeal} aria-describedby={id + '-meal-help'} onChange={(event) => setMeal(event.target.value)} />
            <p id={id + '-meal-help'} className={validMeal ? 'text-xs text-neutral-600' : 'text-xs text-danger-700'}>
              Enter 30–{mealMax} whole minutes. The minimum can never be less than 30.
            </p>
          </div>
        </div>
      </fieldset>
      <div aria-live="polite" className="space-y-1 rounded-lg bg-neutral-50 p-3 text-sm text-neutral-800">
        <h4 className="font-semibold">How breaks are paid under FLSA and Guam rules</h4>
        <p>Rest breaks{validRest ? ` (${+rest} min)` : ''} and on-duty meals are always paid.</p>
        <p>Lunch is unpaid only if the worker confirms they were completely off duty and did no work for the entire break,
          lasting at least {validMeal ? +meal : value.minimum_unpaid_meal_minutes} minutes. Shorter lunches, any work, or no answer mean the whole break is paid.</p>
        <p>A rest break over {value.long_rest_threshold_minutes} minutes or a meal over {value.long_meal_threshold_minutes} minutes counts as a long break. It stays paid until a manager reviews it.</p>
      </div>
      <Button type="submit" disabled={!canSave} loading={saving}>Save break settings</Button>
      <div aria-live="polite" className="min-h-5 text-sm">
        {saved && 'Break settings saved.'}
        {error && <div role="alert" className="text-danger-700">{error} <Button type="button" variant="outline" onClick={reload}>Reload settings</Button></div>}
      </div>
    </form>
  );
}
