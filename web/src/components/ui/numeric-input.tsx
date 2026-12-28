import { forwardRef, useMemo, useRef, useState, type InputHTMLAttributes, type MouseEvent, type WheelEvent } from 'react';
import { controlClassName } from './field-styles';

type BaseProps = Omit<InputHTMLAttributes<HTMLInputElement>, 'type' | 'value' | 'onChange'>;

export interface NumericInputProps extends BaseProps {
  value: number | string | null | undefined;
  onValueChange: (value: number | null) => void;
  emptyValue?: number | null;
  notifyEmptyOnChange?: boolean;
  /** On blur, a blank field goes back to the value it had when editing started. */
  restoreOnEmpty?: boolean;
  min?: number;
  max?: number;
  fixedDecimalsOnBlur?: number;
  /** On blur, the value is rounded with this (hours to hundredths), so the box shows what is saved. */
  roundOnBlur?: (value: number) => number;
}

const PARTIAL_NUMBER_PATTERN = /^-?\d*(?:\.\d*)?$/;

function normalizeNumericValue(value: number | string | null | undefined) {
  if (value == null || value === '') return null;

  const parsed = typeof value === 'number' ? value : Number(value);
  return Number.isFinite(parsed) ? parsed : null;
}

function formatDraftValue(value: number | string | null | undefined, fixedDecimalsOnBlur?: number) {
  const normalized = normalizeNumericValue(value);
  if (normalized == null) return '';
  if (typeof fixedDecimalsOnBlur === 'number') return normalized.toFixed(fixedDecimalsOnBlur);
  return `${normalized}`;
}

function clampValue(value: number, min?: number, max?: number) {
  let next = value;
  if (typeof min === 'number') next = Math.max(min, next);
  if (typeof max === 'number') next = Math.min(max, next);
  return next;
}

export const NumericInput = forwardRef<HTMLInputElement, NumericInputProps>(
  (
    {
      className,
      value,
      onValueChange,
      emptyValue = 0,
      notifyEmptyOnChange = false,
      restoreOnEmpty = false,
      min,
      max,
      fixedDecimalsOnBlur,
      roundOnBlur,
      onFocus,
      onBlur,
      onMouseDown,
      onMouseUp,
      onWheel,
      inputMode = 'decimal',
      ...props
    },
    ref
  ) => {
    const [draft, setDraft] = useState(() => formatDraftValue(value, fixedDecimalsOnBlur));
    const [focused, setFocused] = useState(false);
    const valueAtFocus = useRef<number | null>(null);
    const selectOnMouseUp = useRef(false);
    // Clicked or typed in since it got focus. A window can focus its first field by itself, and
    // the click after that is still the person's first.
    const engaged = useRef(false);
    const allowsNegative = useMemo(() => (typeof min === 'number' ? min < 0 : true), [min]);
    const displayValue = focused ? draft : formatDraftValue(value, fixedDecimalsOnBlur);

    // Report only real changes, so leaving a field untouched doesn't look like an edit.
    const commitValue = (next: number | null) => {
      if (next !== normalizeNumericValue(value)) onValueChange(next);
      setDraft(formatDraftValue(next, fixedDecimalsOnBlur));
    };

    const commitDraft = (rawValue: string) => {
      const trimmed = rawValue.trim();
      if (trimmed === '' || trimmed === '-' || trimmed === '.' || trimmed === '-.') {
        commitValue(restoreOnEmpty ? valueAtFocus.current : emptyValue);
        return;
      }

      const parsed = Number(trimmed);
      if (!Number.isFinite(parsed)) {
        setDraft(formatDraftValue(value, fixedDecimalsOnBlur));
        return;
      }

      const clamped = clampValue(parsed, min, max);
      commitValue(roundOnBlur ? roundOnBlur(clamped) : clamped);
    };

    const handleWheel = (event: WheelEvent<HTMLInputElement>) => {
      if (document.activeElement === event.currentTarget) {
        event.currentTarget.blur();
      }
      onWheel?.(event);
    };

    // Clicking places the cursor after focus selected the number, so the first click selects it
    // again when it ends, unless the person dragged over part of it. Safari also drops the
    // selection after this handler unless its default is stopped.
    const handleMouseDown = (event: MouseEvent<HTMLInputElement>) => {
      selectOnMouseUp.current = !props.readOnly && event.button === 0 && !engaged.current;
      onMouseDown?.(event);
    };

    const handleMouseUp = (event: MouseEvent<HTMLInputElement>) => {
      const input = event.currentTarget;
      const { selectionStart: start, selectionEnd: end, value: { length } } = input;
      if (selectOnMouseUp.current && (start === end || (start === 0 && end === length))) {
        event.preventDefault();
        input.setSelectionRange(0, length);
      }
      selectOnMouseUp.current = false;
      if (event.button === 0) engaged.current = true;
      onMouseUp?.(event);
    };

    return (
      <input
        {...props}
        ref={ref}
        type="text"
        inputMode={inputMode}
        value={displayValue}
        className={controlClassName(className, { invalid: props['aria-invalid'] === true || props['aria-invalid'] === 'true' })}
        onFocus={(event) => {
          setFocused(true);
          valueAtFocus.current = normalizeNumericValue(value);
          setDraft(formatDraftValue(value, fixedDecimalsOnBlur));
          // Typing replaces the number instead of adding to it (80 became 9080).
          if (!props.readOnly) event.currentTarget.select();
          onFocus?.(event);
        }}
        onBlur={(event) => {
          setFocused(false);
          selectOnMouseUp.current = false;
          engaged.current = false;
          commitDraft(event.target.value);
          onBlur?.(event);
        }}
        onMouseDown={handleMouseDown}
        onMouseUp={handleMouseUp}
        onWheel={handleWheel}
        onChange={(event) => {
          const next = event.target.value;
          const pattern = allowsNegative ? PARTIAL_NUMBER_PATTERN : /^\d*(?:\.\d*)?$/;
          engaged.current = true;
          selectOnMouseUp.current = false;
          if (!pattern.test(next)) return;

          setDraft(next);

          if (next === '') {
            // Keep the parent on what blur will commit, so Enter on a blank field saves the same thing.
            if (restoreOnEmpty) onValueChange(valueAtFocus.current);
            else if (notifyEmptyOnChange) onValueChange(emptyValue);
            return;
          }

          const parsed = Number(next);
          if (next !== '' && next !== '-' && next !== '.' && next !== '-.' && Number.isFinite(parsed)) {
            onValueChange(clampValue(parsed, min, max));
          }
        }}
      />
    );
  }
);

NumericInput.displayName = 'NumericInput';
