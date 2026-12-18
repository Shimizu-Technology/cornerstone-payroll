import { useId } from 'react';
import { Input } from '@/components/ui/input';

interface CheckNumberSuggestionFieldProps {
  value: string;
  suggested: string | null;
  onChange: (value: string) => void;
  label?: string;
  className?: string;
  disabled?: boolean;
  /** Why the number can't change, shown instead of the usual help. */
  lockedReason?: string | null;
}

/**
 * A paper check's number, with the suggested next number shown before
 * saving. Saving never assigns a number the person didn't see: keeping the
 * suggestion uses it, clearing the field saves a draft that can't be printed
 * until a number is added.
 */
export function CheckNumberSuggestionField({ value, suggested, onChange, label = 'Check number', className, disabled = false, lockedReason }: CheckNumberSuggestionFieldProps) {
  const helpId = useId();
  const trimmed = value.trim();
  let help: string;
  if (lockedReason) help = lockedReason;
  else if (!trimmed) help = 'No number: saves as a draft that can’t be printed until a number is added.';
  else if (suggested && trimmed === suggested) help = 'Suggested next check number. Clear it to save a draft without a number.';
  else help = 'Saving checks this number isn’t used by another check.';

  return (
    <div className={className}>
      <Input
        label={label}
        placeholder={suggested ? `e.g., ${suggested}` : 'e.g., 1234'}
        inputMode="numeric"
        autoComplete="off"
        value={value}
        disabled={disabled}
        aria-describedby={helpId}
        onChange={(event) => onChange(event.target.value)}
      />
      <p id={helpId} className="mt-1.5 text-xs leading-5 text-neutral-600">
        {help}
        {!lockedReason && !trimmed && suggested && (
          <>
            {' '}
            <button type="button" className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2 sm:min-h-0" onClick={() => onChange(suggested)} disabled={disabled}>
              Use #{suggested}
            </button>
          </>
        )}
      </p>
    </div>
  );
}
