import type { ReactElement, RefObject } from 'react';
import { w4PageLayout, w4Step2WhoFor, type W4Copy, type W4Entries } from '@/employee/w4-contracts';
import { AMOUNT_FIELDS, textValue } from '@/employee/w4-standalone-entries';
import { IrsText } from '@/employee/w4-worksheets';

// The W-4 answer fields for the screens that stand apart from the employee
// app: the assisted W-4 (/assisted-w4) and the emailed W-4 link (/w4). Both
// show the same IRS wording and fields as the employee app's W-4 form.

export function YesNoField({
  field,
  label,
  value,
  onChange,
}: {
  field: string;
  label: string;
  value: boolean | null | undefined;
  onChange: (answer: boolean) => void;
}): ReactElement {
  return (
    <fieldset className="space-y-2">
      <legend className="text-sm font-semibold text-neutral-900">{label}</legend>
      {[true, false].map((answer) => (
        <label key={String(answer)} className="flex min-h-11 cursor-pointer items-center gap-3 text-base text-neutral-900">
          <input
            type="radio"
            name={field}
            required
            checked={value === answer}
            onChange={() => onChange(answer)}
            className="h-4 w-4"
          />
          <span>{answer ? 'Yes' : 'No'}</span>
        </label>
      ))}
    </fieldset>
  );
}

export function TextInputField({
  id,
  label,
  value,
  onChange,
  required = false,
  disabled = false,
  type = 'text',
  inputMode,
  maxLength,
  pattern,
  hint,
  invalid = false,
  errorId,
  inputRef,
}: {
  id: string;
  label: string;
  value?: string;
  onChange?: (value: string) => void;
  required?: boolean;
  disabled?: boolean;
  type?: 'text' | 'password';
  inputMode?: 'numeric' | 'decimal' | 'text';
  maxLength?: number;
  pattern?: string;
  hint?: ReactElement | string;
  invalid?: boolean;
  /** The id of the message that explains why the field is invalid. */
  errorId?: string;
  inputRef?: RefObject<HTMLInputElement | null>;
}): ReactElement {
  const hintId = hint ? `${id}-hint` : undefined;
  const describedBy = [hintId, invalid ? errorId : undefined].filter(Boolean).join(' ') || undefined;
  return (
    <div className="space-y-1.5">
      <label htmlFor={id} className="block text-sm font-semibold text-neutral-900">
        {label}
      </label>
      <input
        ref={inputRef}
        id={id}
        type={type}
        required={required}
        disabled={disabled}
        inputMode={inputMode}
        maxLength={maxLength}
        pattern={pattern}
        autoComplete="off"
        autoCorrect="off"
        autoCapitalize="off"
        spellCheck={false}
        aria-describedby={describedBy}
        aria-invalid={invalid || undefined}
        aria-errormessage={invalid ? errorId : undefined}
        value={value}
        onChange={onChange ? (event) => onChange(event.target.value) : undefined}
        className="block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3.5 py-2.5 text-base text-neutral-950 focus:border-primary-600 focus:outline-none focus:ring-2 focus:ring-primary-500/30 disabled:bg-neutral-100 disabled:text-neutral-500"
      />
      {hint && (
        <p id={hintId} className="text-sm text-neutral-600">
          {hint}
        </p>
      )}
    </div>
  );
}

export function StepFields({
  screen,
  year,
  copy,
  entries,
  setEntry,
  idPrefix = 'assisted-w4',
}: {
  screen: 'filing' | 'jobs' | 'credits' | 'adjustments' | 'exempt';
  year: number;
  copy: W4Copy;
  entries: W4Entries;
  setEntry: (key: string, value: string | boolean) => void;
  idPrefix?: string;
}): ReactElement {
  const nra = entries.nonresident_alien === true;
  const exempt = entries.exempt_intent === true;
  const pages = w4PageLayout(year);
  const official = (text: string): ReactElement => <IrsText text={text} nra={nra} pages={pages} />;

  if (screen === 'exempt') {
    return (
      <div className="space-y-4">
        <p className="text-base leading-6 text-neutral-800">{official(copy.exempt)}</p>
        {nra ? (
          <p className="text-base font-medium text-neutral-900">Notice 1392 says, “Do not claim that you are exempt.”</p>
        ) : (
          <YesNoField
            field="withholding_exempt"
            label="Do you claim exemption from withholding?"
            value={entries.withholding_exempt === true ? true : entries.withholding_exempt === false ? false : null}
            onChange={(checked) => setEntry('withholding_exempt', checked)}
          />
        )}
        <p className="text-sm text-neutral-600">Claiming exemption clears Steps 1(c) through 4.</p>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      {exempt && <p className="rounded-xl bg-neutral-100 px-3.5 py-2.5 text-sm text-neutral-700">These entries are blank when you claim exemption.</p>}
      {screen === 'filing' && (
        <>
          <fieldset className="space-y-2.5" disabled={exempt || nra}>
            <legend className="text-sm font-semibold text-neutral-900">Filing status</legend>
            {Object.entries(copy.filing.options).map(([value, label]) => (
              <label key={value} className="flex min-h-11 cursor-pointer items-start gap-3 text-base text-neutral-900">
                <input
                  type="radio"
                  name="filing_status"
                  required
                  value={value}
                  checked={entries.filing_status === value}
                  onChange={() => setEntry('filing_status', value)}
                  className="mt-1.5 h-4 w-4 shrink-0"
                />
                <span>{label}</span>
              </label>
            ))}
          </fieldset>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.filing.caution)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.filing.tip)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.filing.skip)}</p>
          {nra && (
            <p className="text-sm font-medium text-neutral-900">
              Notice 1392 requires Single or Married filing separately, regardless of your actual filing status.
            </p>
          )}
        </>
      )}
      {screen === 'jobs' && (
        <>
          {!exempt && <p className="text-base font-semibold leading-6 text-neutral-900">{w4Step2WhoFor(nra)}</p>}
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.intro)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.a)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.b)}</p>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.c)}</p>
          <label className="flex min-h-11 cursor-pointer items-center gap-3 text-base font-semibold text-neutral-900">
            <input
              type="checkbox"
              checked={entries.w4_step2_multiple_jobs === true}
              disabled={exempt}
              onChange={(event) => setEntry('w4_step2_multiple_jobs', event.target.checked)}
              className="h-4 w-4"
            />
            <span>Check the box in Step 2(c)</span>
          </label>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.jobs.end)}</p>
          {nra && (
            <>
              <p className="text-sm leading-6 text-neutral-700">
                Under {official('Notice 1392')}, Step 2 is for your own jobs only, not a spouse’s job. If you use Step 2(b), “Nonresident Alien” goes on only one Form W-4. If you use Step 2(c), which is for two jobs only, it goes only on the form for your highest paying job. Otherwise, it goes on your Form W-4.
              </p>
              <YesNoField
                field="nra_notation"
                label="Should “Nonresident Alien” appear on this Form W-4?"
                value={typeof entries.nra_notation === 'boolean' ? entries.nra_notation : null}
                onChange={(checked) => setEntry('nra_notation', checked)}
              />
            </>
          )}
        </>
      )}
      {screen === 'credits' && (
        <>
          <p className="text-sm leading-6 text-neutral-700">{official(copy.credits.intro)}</p>
          {nra && (
            <p className="text-sm leading-6 text-neutral-700">
              See {official('Notice 1392')} for which nonresident aliens may claim credits in Step 3. Your payroll firm reviews entries you make here.
            </p>
          )}
        </>
      )}
      {screen === 'adjustments' && nra && (
        <p className="text-sm leading-6 text-neutral-700">
          {official('Notice 1392')} explains limits on itemized deductions that may apply to you.
        </p>
      )}
      {(screen === 'credits' || screen === 'adjustments') && AMOUNT_FIELDS[screen].map(([key, label]) => (
        <TextInputField
          key={key}
          id={`${idPrefix}-${key}`}
          label={label}
          hint={official(copy[screen][key])}
          inputMode="decimal"
          maxLength={11}
          pattern={'[0-9]{1,8}(\\.[0-9]{1,2})?'}
          disabled={exempt}
          value={textValue(entries, key)}
          onChange={(value) => setEntry(key, value)}
        />
      ))}
    </div>
  );
}
