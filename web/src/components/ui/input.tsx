import { useId, forwardRef, type InputHTMLAttributes, type WheelEvent } from 'react';
import { controlClassName, FIELD_LABEL } from './field-styles';

export interface InputProps extends InputHTMLAttributes<HTMLInputElement> {
  label?: string;
  /** Whose or which one this is, where the card around it already shows it: read aloud, not repeated on screen. */
  labelFor?: string;
  /** Full name shown on hover when the visible label is abbreviated. */
  labelTitle?: string;
  error?: string;
  helperText?: string;
}

const Input = forwardRef<HTMLInputElement, InputProps>(
  ({ className, label, labelFor, labelTitle, error, helperText, id, type = 'text', max, onWheel, ...props }, ref) => {
    const generatedId = useId();
    const inputId = id || generatedId;
    const handleWheel = (event: WheelEvent<HTMLInputElement>) => {
      if (type === 'number' && document.activeElement === event.currentTarget) {
        event.currentTarget.blur();
      }

      onWheel?.(event);
    };

    return (
      <div className="space-y-1.5">
        {label && (
          <label htmlFor={inputId} className={FIELD_LABEL} title={labelTitle}>
            {label}{labelFor && <span className="sr-only">: {labelFor}</span>}
          </label>
        )}
        <input
          ref={ref}
          id={inputId}
          type={type}
          // Chrome uses max to limit the year segment to four digits.
          max={max ?? (type === 'date' ? '9999-12-31' : type === 'datetime-local' ? '9999-12-31T23:59:59.999' : undefined)}
          className={controlClassName(className, { invalid: !!error })}
          aria-invalid={error ? 'true' : 'false'}
          aria-describedby={error ? `${inputId}-error` : helperText ? `${inputId}-helper` : undefined}
          {...props}
          onWheel={handleWheel}
        />
        {error && (
          <p id={`${inputId}-error`} className="whitespace-pre-line text-sm text-danger-600">
            {error}
          </p>
        )}
        {helperText && !error && (
          <p id={`${inputId}-helper`} className="text-sm text-neutral-500">
            {helperText}
          </p>
        )}
      </div>
    );
  }
);

Input.displayName = 'Input';

export { Input };
