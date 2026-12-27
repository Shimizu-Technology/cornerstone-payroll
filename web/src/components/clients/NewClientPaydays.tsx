import { useEffect, useId, useState, type ReactElement } from 'react';
import { CalendarDays } from 'lucide-react';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  newClientApi,
  type NewClientPayFrequency,
  type NewClientPaySchedule,
  type PaydayPreview,
} from '@/services/newClient';

export interface NewClientPaydaysValue {
  /** "later" is "I don't know yet": the client is saved without a pay schedule. */
  mode: 'now' | 'later';
  frequency: NewClientPayFrequency;
  first_pay_date: string;
  pay_date_offset_days: number;
}

export const EMPTY_NEW_CLIENT_PAYDAYS: NewClientPaydaysValue = {
  mode: 'now',
  frequency: 'biweekly',
  first_pay_date: '',
  pay_date_offset_days: 5,
};

const FREQUENCIES: Array<{ value: NewClientPayFrequency; label: string }> = [
  { value: 'weekly', label: 'Every week' },
  { value: 'biweekly', label: 'Every two weeks' },
  { value: 'semimonthly', label: 'Twice a month (1st–15th and 16th–end of month)' },
];

const OFFSET_CHOICES = Array.from({ length: 8 }, (_, days) => ({
  value: String(days),
  label: days === 0 ? 'The day the pay period ends' : `${days} ${days === 1 ? 'day' : 'days'} after it ends`,
}));

/** What Save sends: nothing when they don't know yet. */
export function newClientPaySchedule(value: NewClientPaydaysValue): NewClientPaySchedule | null {
  if (value.mode === 'later') return null;
  return { frequency: value.frequency, first_pay_date: value.first_pay_date, pay_date_offset_days: value.pay_date_offset_days };
}

export type PaydayPreviewState =
  | { status: 'idle' }
  | { status: 'loading' }
  | { status: 'ready'; preview: PaydayPreview }
  | { status: 'invalid'; message: string };

interface NewClientPaydaysProps {
  value: NewClientPaydaysValue;
  onChange: (value: NewClientPaydaysValue) => void;
  onPreviewChange?: (state: PaydayPreviewState) => void;
  disabled?: boolean;
}

/**
 * Payday and first pay date in the New client form. The first three paydays
 * come from the server, with the firm's weekend and holiday rule, from the
 * same code that dates real pay runs; nothing is saved until the client is.
 */
export function NewClientPaydays({ value, onChange, onPreviewChange, disabled = false }: NewClientPaydaysProps): ReactElement {
  const id = useId();
  const [preview, setPreview] = useState<PaydayPreviewState>({ status: 'idle' });
  const { mode, frequency, first_pay_date: firstPayDate, pay_date_offset_days: offset } = value;

  useEffect(() => {
    if (mode === 'later' || !firstPayDate) {
      setPreview({ status: 'idle' });
      return undefined;
    }
    const controller = new AbortController();
    setPreview({ status: 'loading' });
    const timer = window.setTimeout(() => {
      newClientApi.paydayPreview({ frequency, first_pay_date: firstPayDate, pay_date_offset_days: offset }, { signal: controller.signal })
        .then((response) => setPreview({ status: 'ready', preview: response.payday_preview }))
        .catch((error: unknown) => {
          if (controller.signal.aborted) return;
          setPreview({
            status: 'invalid',
            message: error instanceof ApiError || error instanceof Error ? error.message : 'Could not show the paydays. Try again.',
          });
        });
    }, 250);
    return () => {
      controller.abort();
      window.clearTimeout(timer);
    };
  }, [mode, frequency, firstPayDate, offset]);

  useEffect(() => { onPreviewChange?.(preview); }, [preview, onPreviewChange]);

  const set = (patch: Partial<NewClientPaydaysValue>) => onChange({ ...value, ...patch });

  return (
    <fieldset disabled={disabled} className="min-w-0 space-y-4 border-0 p-0" aria-describedby={`${id}-help`}>
      <legend className="w-full border-b pb-1 text-sm font-medium text-neutral-700">Paydays</legend>
      <p id={`${id}-help`} className="text-sm text-neutral-600">How often this client pays its people, and its first payday here. You can change this later on Pay schedule.</p>
      <div role="radiogroup" aria-label="Do you know the paydays?" className="flex flex-col gap-2 sm:flex-row sm:gap-6">
        <label className="flex min-h-11 items-center gap-2 text-sm">
          <input type="radio" name={`${id}-mode`} checked={mode === 'now'} onChange={() => set({ mode: 'now' })} />
          Set the paydays now
        </label>
        <label className="flex min-h-11 items-center gap-2 text-sm">
          <input type="radio" name={`${id}-mode`} checked={mode === 'later'} onChange={() => set({ mode: 'later' })} />
          I don’t know yet
        </label>
      </div>

      {mode === 'later' ? (
        <p className="rounded-lg border border-neutral-200 bg-neutral-50 px-4 py-3 text-sm text-neutral-700">
          The client is saved without paydays. Its Client overview lists “Paydays” as still to do until you set them on Pay schedule.
        </p>
      ) : (
        <>
          <div className="grid grid-cols-1 gap-4 md:grid-cols-3">
            <Select id={`${id}-frequency`} label="How often are they paid?" value={frequency}
              onChange={(event) => set({ frequency: event.target.value as NewClientPayFrequency })}>
              {FREQUENCIES.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
            </Select>
            <Input id={`${id}-first`} label="First payday" type="date" value={firstPayDate}
              onChange={(event) => set({ first_pay_date: event.target.value })} />
            <Select id={`${id}-offset`} label="Payday falls" value={String(offset)}
              onChange={(event) => set({ pay_date_offset_days: Number(event.target.value) })}>
              {OFFSET_CHOICES.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
            </Select>
          </div>
          <p className="text-xs text-neutral-600">Monthly pay, or a pattern like the 2nd and 4th Friday? Choose “I don’t know yet” and set it on Pay schedule after saving.</p>
          <PreviewPanel state={preview} />
        </>
      )}
    </fieldset>
  );
}

function PreviewPanel({ state }: { state: PaydayPreviewState }): ReactElement {
  if (state.status === 'idle') {
    return <p className="min-h-11 text-sm text-neutral-600">Enter the first payday to see the first three.</p>;
  }
  if (state.status === 'loading') {
    return <p role="status" className="min-h-11 text-sm text-neutral-600">Working out the first three paydays…</p>;
  }
  if (state.status === 'invalid') {
    return <p role="alert" className="rounded-lg border border-danger-200 bg-danger-50 px-4 py-3 text-sm text-danger-800">{state.message}</p>;
  }

  const { preview } = state;
  return (
    <section aria-label="First three paydays" className="rounded-lg border border-primary-100 bg-primary-50/40 p-4">
      <p className="text-sm text-neutral-800">{preview.summary}</p>
      <h5 className="mt-3 text-xs font-semibold text-neutral-700">First three paydays</h5>
      <ol className="mt-2 divide-y divide-primary-100">
        {preview.paydays.map((payday) => (
          <li key={payday.period_end} className="flex flex-col gap-1 py-2 sm:flex-row sm:items-start sm:gap-4">
            <span className="flex min-w-44 items-center gap-2 font-semibold text-neutral-950">
              <CalendarDays className="h-4 w-4 shrink-0 text-primary-700" aria-hidden="true" />
              {formatDate(payday.pay_date, { includeWeekday: true })}
            </span>
            <span className="text-sm text-neutral-700">
              For {formatDateRange(payday.period_start, payday.period_end)}
              {(payday.moved || payday.needs_decision) && payday.reason && (
                <span className="mt-1 block text-neutral-700">{payday.reason}</span>
              )}
            </span>
          </li>
        ))}
      </ol>
    </section>
  );
}
