import { formatDate } from '@/lib/utils';
import type { PayChangeEffectiveDates } from '@/types';

interface NewRateStartProps {
  /** Set only while the rate beside this line differs from the saved one. */
  dates?: PayChangeEffectiveDates;
  startsOn: string | null;
}

/** When the rate just typed starts, said right beside it. The full choice stays under the pay boxes. */
export function NewRateStart({ dates, startsOn }: NewRateStartProps) {
  if (!dates) return null;
  return (
    <p className="mt-1 flex flex-wrap items-center gap-x-2 text-sm font-semibold text-neutral-900">
      <span role="status">{startsOn ? `Starts on ${formatDate(startsOn)}` : 'No start date yet'}</span>
      <button type="button" className="inline-flex min-h-11 items-center text-primary-700 underline" onClick={() => {
        const choice = document.querySelector<HTMLInputElement>('input[name="compensation_effective_on"]:checked')
          ?? document.querySelector<HTMLInputElement>('input[name="compensation_effective_on"]');
        choice?.focus({ preventScroll: true });
        choice?.closest('fieldset')?.scrollIntoView?.({ block: 'center' });
      }}>{startsOn ? 'Change the date' : 'Choose a date'}</button>
    </p>
  );
}
