import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { Link } from 'react-router';
import { ArrowLeft, ArrowRight, CheckCircle2, Loader2, Plus, RotateCcw, ShieldAlert, Timer, Trash2, UserRoundPlus } from 'lucide-react';
import { FallbackGuidance } from './InquiryForm';
import { sentenceStart, type SiteColors } from './site-data';
import {
  emptyDependent, emptyIntake, FILING_STATUSES, hasSpouse, INTAKE_STEPS, intakePayload, MAX_DEPENDENTS, serverFieldErrors, stepForField,
  taxYearOptions, validateAll, validateStep, type IntakeDependent, type IntakeStep, type IntakeValues, type YesNo,
} from './tax-intake-fields';
import { clearIntakeStorage, intakeWasSent, markIntakeSent, readIntakeDraft, saveIntakeDraft } from './tax-intake-draft';
import { submitTaxIntake, type IntakeReceipt } from './submit-tax-intake';
import { readFrontDeskCode } from './front-desk-code';
import { TaxIntakeDocuments } from './TaxIntakeDocuments';
import { useKioskCountdown } from './useKioskCountdown';
import type { WebsiteBranding } from './types';

type Phase = 'form' | 'documents' | 'done';
type SendStatus = 'idle' | 'sending' | 'unavailable' | 'too_large';

const FIELD_ORDER = [
  'first_name', 'last_name', 'email', 'phone', 'date_of_birth', 'mailing_address', 'tax_year', 'filing_status', 'spouse_name', 'spouse_dob',
  'dependents', 'has_prior_year_return', 'has_crypto_transactions', 'other_income', 'changes_from_prior_year', 'wants_direct_deposit',
  'bank_account_type', 'bank_routing_number', 'bank_account_number', 'comments', 'notification_preference', 'notice_acknowledged',
  'source', 'submission',
];
/** Fields with no error line under them: the API can name them, so they show in an alert at the top of the step. */
const UNSLOTTED_FIELDS = new Set(['submission', 'source', 'has_prior_year_return', 'has_crypto_transactions', 'wants_direct_deposit', 'notification_preference']);

const fieldRank = (field: string): number => {
  const index = FIELD_ORDER.indexOf(field.split('.')[0]);
  return index === -1 ? FIELD_ORDER.length : index;
};
const inFieldOrder = (fields: string[]): string[] => [...fields].sort((a, b) => fieldRank(a) - fieldRank(b));

interface PersonalTaxIntakeProps {
  branding: WebsiteBranding;
  siteName: string;
  colors: SiteColors;
  /** Front-desk mode: nothing is kept, and a finished intake clears itself after 15 seconds. */
  kiosk: boolean;
  /** The Business Tax Inquiry form, linked for visitors asking about a business. */
  businessInquiryPath?: string;
}

interface InitialState {
  step: IntakeStep;
  values: IntakeValues;
  restored: boolean;
  sentBefore: boolean;
}

function initialState(kiosk: boolean): InitialState {
  if (kiosk) return { step: 'about', values: emptyIntake(), restored: false, sentBefore: false };
  const draft = readIntakeDraft();
  return { step: draft?.step ?? 'about', values: draft?.values ?? emptyIntake(), restored: Boolean(draft), sentBefore: !draft && intakeWasSent() };
}

/**
 * Public Personal Tax Intake (#991): four short steps, then optional
 * supporting documents. The page never says whether an email or person is
 * already a client, and never asks for a Social Security number. Outside
 * kiosk mode the answers survive a reload in this tab, without birth dates
 * or bank details.
 */
export function PersonalTaxIntake({ branding, siteName, colors, kiosk, businessInquiryPath }: PersonalTaxIntakeProps): ReactElement {
  const formId = useId();
  const [initial] = useState(() => initialState(kiosk));
  const [phase, setPhase] = useState<Phase>('form');
  const [step, setStep] = useState<IntakeStep>(initial.step);
  const [values, setValues] = useState<IntakeValues>(initial.values);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [status, setStatus] = useState<SendStatus>('idle');
  const [receipt, setReceipt] = useState<IntakeReceipt | null>(null);
  const [restored, setRestored] = useState(initial.restored);
  const [sentBefore, setSentBefore] = useState(initial.sentBefore);
  const [uploading, setUploading] = useState(false);
  const [generation, setGeneration] = useState(0);
  const formRef = useRef<HTMLFormElement>(null);
  const headingRef = useRef<HTMLHeadingElement>(null);
  const resultRef = useRef<HTMLDivElement>(null);
  const sending = useRef(false);
  // The questionnaire request in flight; a reset or unmount aborts it, so a late answer never lands on the next visitor.
  const submitController = useRef<AbortController | null>(null);
  const fieldId = (name: string): string => `${formId}-${name}`;

  // A kiosk never keeps anything, including a draft an earlier, non-kiosk visit left in this tab.
  useEffect(() => { if (kiosk) clearIntakeStorage(); }, [kiosk]);
  useEffect(() => {
    if (!kiosk && phase === 'form' && !sentBefore) saveIntakeDraft({ step, values });
  }, [kiosk, phase, sentBefore, step, values]);
  useEffect(() => () => submitController.current?.abort(), []);

  const focusHeading = (): void => { requestAnimationFrame(() => headingRef.current?.focus()); };

  /** Clears every answer, the upload token, the file list and this tab's storage. */
  const reset = useCallback(() => {
    submitController.current?.abort();
    submitController.current = null;
    sending.current = false;
    clearIntakeStorage();
    setValues(emptyIntake());
    setErrors({});
    setStep('about');
    setStatus('idle');
    setReceipt(null);
    setRestored(false);
    setSentBefore(false);
    setUploading(false);
    setPhase('form');
    // A new generation remounts the form and the documents list, dropping any chosen files.
    setGeneration((value) => value + 1);
    requestAnimationFrame(() => {
      globalThis.scrollTo?.({ top: 0 });
      headingRef.current?.focus();
    });
  }, []);

  const countdown = useKioskCountdown(kiosk && phase !== 'form', uploading, reset);

  // The "already sent" note stays until someone starts a new intake; from then on it's a draft like any other.
  const touch = (): void => { if (sentBefore) setSentBefore(false); };
  const changeDependents = (change: (dependents: IntakeDependent[]) => IntakeDependent[]): void => {
    touch();
    setValues((current) => ({ ...current, dependents: change(current.dependents) }));
  };
  const update = <K extends keyof IntakeValues>(name: K, value: IntakeValues[K]): void => {
    touch();
    setValues((current) => ({ ...current, [name]: value }));
    if (errors[name]) setErrors((current) => Object.fromEntries(Object.entries(current).filter(([key]) => key !== name)));
  };
  const updateDependent = (index: number, field: keyof IntakeDependent, value: string): void => {
    changeDependents((dependents) => dependents.map((item, at) => (at === index ? { ...item, [field]: value } : item)));
    const key = `dependents.${index}.${field}`;
    if (errors[key]) setErrors((current) => Object.fromEntries(Object.entries(current).filter(([name]) => name !== key)));
  };

  const focusFirstError = (found: Record<string, string>): void => {
    const first = inFieldOrder(Object.keys(found))[0];
    if (!first) return;
    requestAnimationFrame(() => (
      formRef.current?.querySelector<HTMLElement>(`[data-field="${first}"]`) ?? formRef.current?.querySelector<HTMLElement>('[data-intake-alert]')
    )?.focus());
  };

  const stepIndex = INTAKE_STEPS.findIndex(([key]) => key === step);
  const goTo = (next: IntakeStep): void => {
    setStep(next);
    setErrors({});
    setStatus((current) => (current === 'sending' ? current : 'idle'));
    focusHeading();
  };

  const send = async (): Promise<void> => {
    const found = validateAll(values);
    if (Object.keys(found).length > 0) {
      setErrors(found);
      const target = stepForField(inFieldOrder(Object.keys(found))[0]);
      if (target !== step) setStep(target);
      focusFirstError(found);
      return;
    }
    if (sending.current) return;
    sending.current = true;
    const request = new AbortController();
    submitController.current = request;
    setStatus('sending');
    try {
      const result = await submitTaxIntake(intakePayload(values, kiosk ? 'kiosk' : 'public_intake'), request.signal, undefined, kiosk ? readFrontDeskCode() : null);
      // Started over (or left) while it was sending: this answer belongs to nobody on screen now.
      if (request.signal.aborted || submitController.current !== request) return;
      if (result.kind === 'received') {
        if (kiosk) clearIntakeStorage();
        else markIntakeSent();
        setReceipt(result.receipt);
        setStatus('idle');
        setPhase('documents');
        focusHeading();
      } else if (result.kind === 'invalid') {
        const fieldErrors = serverFieldErrors(result.fields);
        setErrors(fieldErrors);
        setStatus('idle');
        const target = stepForField(inFieldOrder(result.fields)[0]);
        if (target !== step) setStep(target);
        focusFirstError(fieldErrors);
      } else {
        setStatus(result.kind);
        requestAnimationFrame(() => resultRef.current?.focus());
      }
    } finally {
      if (submitController.current === request) {
        submitController.current = null;
        sending.current = false;
      }
    }
  };

  const onSubmit = (event: FormEvent<HTMLFormElement>): void => {
    event.preventDefault();
    if (status === 'sending') return;
    if (step !== 'review') {
      const found = validateStep(step, values);
      setErrors(found);
      if (Object.keys(found).length > 0) {
        focusFirstError(found);
        return;
      }
      goTo(INTAKE_STEPS[stepIndex + 1][0]);
      return;
    }
    void send();
  };

  const kioskBar = kiosk && phase !== 'form' && (
    <div role="timer" aria-live="off" className="flex flex-col gap-3 rounded-xl border border-slate-300 bg-slate-50 p-4 sm:flex-row sm:items-center sm:justify-between">
      <p className="flex items-start gap-2 text-slate-900">
        <Timer aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-slate-700" />
        <span>
          {uploading ? 'Waiting for your upload to finish.' : <>For your privacy, this screen clears in <strong data-testid="kiosk-seconds-left">{countdown.secondsLeft}</strong> second{countdown.secondsLeft === 1 ? '' : 's'}.</>}
        </span>
      </p>
      <button type="button" onClick={reset} className="inline-flex min-h-11 w-full shrink-0 items-center justify-center gap-2 rounded-lg px-5 font-semibold sm:w-auto" style={{ backgroundColor: colors.primary, color: colors.onPrimary }}>
        <UserRoundPlus aria-hidden="true" className="h-5 w-5" />Start next person
      </button>
    </div>
  );

  if (phase !== 'form' && receipt) {
    return (
      <div key={generation} className="min-w-0 space-y-6">
        <div className="rounded-2xl border border-emerald-200 bg-emerald-50 p-6 sm:p-8">
          <div className="flex items-start gap-3">
            <CheckCircle2 aria-hidden="true" className="mt-0.5 h-6 w-6 shrink-0 text-emerald-700" />
            <div className="min-w-0">
              <h2 ref={headingRef} tabIndex={-1} className="text-xl font-semibold text-emerald-950 outline-none">
                {phase === 'done' ? 'You’re all set' : 'Thanks, we got your answers'}
              </h2>
              <p className="mt-1 text-emerald-900">
                {sentenceStart(siteName)} will review them and contact you about next steps. Nothing is filed until the office goes over it with you.
              </p>
            </div>
          </div>
        </div>
        {kioskBar}
        {phase === 'documents' && (
          <>
            <TaxIntakeDocuments
              receipt={receipt}
              branding={branding}
              siteName={siteName}
              colors={colors}
              kiosk={kiosk}
              onBusyChange={setUploading}
              onActivity={countdown.restart}
            />
            <div className="flex flex-col gap-3 sm:flex-row sm:justify-end">
              <button
                type="button"
                disabled={uploading}
                onClick={() => { setPhase('done'); countdown.restart(); focusHeading(); }}
                className="inline-flex min-h-11 w-full items-center justify-center gap-2 rounded-lg px-6 font-semibold shadow-sm disabled:cursor-wait disabled:opacity-70 sm:w-auto"
                style={{ backgroundColor: colors.primary, color: colors.onPrimary }}
              >
                {uploading ? 'Uploading…' : 'I’m finished'}
              </button>
            </div>
          </>
        )}
        {phase === 'done' && !kiosk && (
          <button type="button" onClick={reset} className="inline-flex min-h-11 items-center gap-2 rounded-lg px-1 font-semibold text-slate-900 underline underline-offset-4">
            <RotateCcw aria-hidden="true" className="h-4 w-4" />Start another person’s intake
          </button>
        )}
      </div>
    );
  }

  const input = 'mt-1.5 block min-h-11 w-full min-w-0 rounded-lg border border-slate-300 bg-white px-3 py-2 text-base text-slate-900 shadow-sm placeholder:text-slate-500 focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-offset-1';
  const ring = { ['--tw-ring-color' as string]: colors.primary };
  const errorText = (name: string): ReactElement | null => errors[name]
    ? <p id={`${fieldId(name)}-error`} className="mt-1 text-sm text-red-700">{errors[name]}</p>
    : null;
  const describedBy = (name: string, hint?: string): string | undefined =>
    [hint ? `${fieldId(name)}-hint` : undefined, errors[name] ? `${fieldId(name)}-error` : undefined].filter(Boolean).join(' ') || undefined;
  const label = (name: string, text: string, required = false): ReactElement => (
    <label htmlFor={fieldId(name)} className="block text-sm font-medium text-slate-800">
      {text}
      {required ? <span className="text-red-700" aria-hidden="true"> *</span> : <span className="font-normal text-slate-600"> (optional)</span>}
    </label>
  );
  const hintText = (name: string, hint?: string): ReactElement | null => hint ? <p id={`${fieldId(name)}-hint`} className="mt-1 text-sm text-slate-600">{hint}</p> : null;
  const textField = (name: keyof IntakeValues, text: string, options: { type?: string; autoComplete?: string; required?: boolean; hint?: string; inputMode?: 'numeric' | 'tel' | 'email' } = {}): ReactElement => (
    <div className="min-w-0">
      {label(name, text, options.required)}
      <input
        id={fieldId(name)}
        data-field={name}
        name={name}
        type={options.type ?? 'text'}
        inputMode={options.inputMode}
        autoComplete={kiosk ? 'off' : options.autoComplete}
        value={String(values[name] ?? '')}
        onChange={(event) => update(name, event.target.value as never)}
        required={options.required}
        aria-invalid={errors[name] ? true : undefined}
        aria-describedby={describedBy(name, options.hint)}
        className={input}
        style={ring}
      />
      {hintText(name, options.hint)}
      {errorText(name)}
    </div>
  );
  const textArea = (name: keyof IntakeValues, text: string, hint?: string): ReactElement => (
    <div className="min-w-0">
      {label(name, text)}
      <textarea
        id={fieldId(name)}
        data-field={name}
        name={name}
        rows={3}
        maxLength={5000}
        autoComplete={kiosk ? 'off' : undefined}
        value={String(values[name] ?? '')}
        onChange={(event) => update(name, event.target.value as never)}
        aria-invalid={errors[name] ? true : undefined}
        aria-describedby={describedBy(name, hint)}
        className={input}
        style={ring}
      />
      {hintText(name, hint)}
      {errorText(name)}
    </div>
  );
  const choice = (name: 'has_prior_year_return' | 'has_crypto_transactions', legend: string): ReactElement => (
    <fieldset className="min-w-0">
      <legend className="text-sm font-medium text-slate-800">{legend} <span className="font-normal text-slate-600">(optional)</span></legend>
      <div className="mt-2 flex flex-wrap gap-2">
        {([['yes', 'Yes'], ['no', 'No']] as Array<[YesNo, string]>).map(([value, text]) => (
          <label key={value} className="flex min-h-11 cursor-pointer items-center gap-2 rounded-lg border border-slate-200 px-4 text-sm text-slate-800 hover:bg-slate-50">
            <input
              type="radio"
              name={name}
              value={value}
              data-field={value === 'yes' ? name : undefined}
              checked={values[name] === value}
              onChange={() => update(name, value)}
              className="h-5 w-5"
              style={{ accentColor: colors.primary }}
            />
            {text}
          </label>
        ))}
      </div>
    </fieldset>
  );

  const stepContent: Record<IntakeStep, ReactNode> = {
    about: (
      <div className="grid gap-5 sm:grid-cols-2">
        {textField('first_name', 'First name', { autoComplete: 'given-name', required: true })}
        {textField('last_name', 'Last name', { autoComplete: 'family-name', required: true })}
        {textField('email', 'Email', { type: 'email', autoComplete: 'email', required: true, inputMode: 'email' })}
        {textField('phone', 'Phone', { type: 'tel', autoComplete: 'tel', inputMode: 'tel' })}
        {textField('date_of_birth', 'Date of birth', { type: 'date', autoComplete: 'bday' })}
        <div className="min-w-0 sm:col-span-2">{textArea('mailing_address', 'Mailing address')}</div>
      </div>
    ),
    household: (
      <div className="space-y-5">
        <div className="grid gap-5 sm:grid-cols-2">
          <div className="min-w-0">
            {label('tax_year', 'Which tax year is this for?', true)}
            <select id={fieldId('tax_year')} data-field="tax_year" value={values.tax_year} onChange={(event) => update('tax_year', event.target.value)} aria-describedby={describedBy('tax_year')} className={input} style={ring}>
              {taxYearOptions().map((year) => <option key={year} value={year}>{year}</option>)}
            </select>
            {errorText('tax_year')}
          </div>
          <div className="min-w-0">
            {label('filing_status', 'Filing status')}
            <select id={fieldId('filing_status')} data-field="filing_status" value={values.filing_status} onChange={(event) => update('filing_status', event.target.value)} aria-describedby={describedBy('filing_status')} className={input} style={ring}>
              <option value="">Not sure yet</option>
              {FILING_STATUSES.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
            </select>
            {errorText('filing_status')}
          </div>
          {hasSpouse(values) && textField('spouse_name', 'Spouse’s full name', { autoComplete: 'off' })}
          {hasSpouse(values) && textField('spouse_dob', 'Spouse’s date of birth', { type: 'date', autoComplete: 'off' })}
        </div>
        <fieldset className="min-w-0">
          <legend className="text-sm font-medium text-slate-800">Dependents <span className="font-normal text-slate-600">(optional)</span></legend>
          <p className="mt-1 text-sm text-slate-600">Children or other people you support. Up to {MAX_DEPENDENTS}.</p>
          {errors.dependents && <p className="mt-1 text-sm text-red-700" data-field="dependents" tabIndex={-1}>{errors.dependents}</p>}
          <ul className="mt-3 space-y-3">
            {values.dependents.map((dependent, index) => {
              const key = (field: keyof IntakeDependent): string => `dependents.${index}.${field}`;
              const dependentField = (field: keyof IntakeDependent, text: string, type = 'text'): ReactElement => (
                <div className="min-w-0">
                  <label htmlFor={fieldId(key(field))} className="block text-sm font-medium text-slate-800">{text}</label>
                  <input
                    id={fieldId(key(field))}
                    data-field={key(field)}
                    type={type}
                    autoComplete="off"
                    value={dependent[field]}
                    onChange={(event) => updateDependent(index, field, event.target.value)}
                    aria-invalid={errors[key(field)] ? true : undefined}
                    aria-describedby={errors[key(field)] ? `${fieldId(key(field))}-error` : undefined}
                    className={input}
                    style={ring}
                  />
                  {errorText(key(field))}
                </div>
              );
              return (
                <li key={index} className="rounded-xl border border-slate-200 p-4">
                  <div className="flex items-center justify-between gap-3">
                    <p className="font-semibold text-slate-900">Dependent {index + 1}</p>
                    <button
                      type="button"
                      onClick={() => changeDependents((dependents) => dependents.filter((_, at) => at !== index))}
                      aria-label={`Remove dependent ${index + 1}`}
                      className="inline-flex min-h-11 items-center gap-1.5 rounded-lg px-3 text-sm font-semibold text-slate-800 hover:bg-slate-100"
                    >
                      <Trash2 aria-hidden="true" className="h-4 w-4" />Remove
                    </button>
                  </div>
                  <div className="mt-2 grid gap-4 sm:grid-cols-3">
                    {dependentField('name', 'Full name')}
                    {dependentField('relationship', 'Relationship to you')}
                    {dependentField('date_of_birth', 'Date of birth', 'date')}
                  </div>
                </li>
              );
            })}
          </ul>
          {values.dependents.length < MAX_DEPENDENTS && (
            <button
              type="button"
              onClick={() => changeDependents((dependents) => [...dependents, emptyDependent()])}
              className="mt-3 inline-flex min-h-11 items-center gap-2 rounded-lg border border-slate-300 px-4 text-sm font-semibold text-slate-900 hover:bg-slate-50"
            >
              <Plus aria-hidden="true" className="h-4 w-4" />Add a dependent
            </button>
          )}
        </fieldset>
      </div>
    ),
    income: (
      <div className="space-y-5">
        <div className="grid gap-5 sm:grid-cols-2">
          {choice('has_prior_year_return', 'Did you file a tax return last year?')}
          {choice('has_crypto_transactions', 'Did you buy, sell, or trade cryptocurrency?')}
        </div>
        {textArea('other_income', 'Other income', 'For example rental income, side work, retirement, or Social Security.')}
        {textArea('changes_from_prior_year', 'What changed since last year?', 'A new job, a move, a marriage, a new baby, a home purchase.')}
        <label className="flex min-h-11 cursor-pointer items-start gap-3 rounded-lg border border-slate-200 p-3 text-slate-800">
          <input
            type="checkbox"
            data-field="wants_direct_deposit"
            checked={values.wants_direct_deposit}
            onChange={(event) => update('wants_direct_deposit', event.target.checked)}
            className="mt-0.5 h-5 w-5 shrink-0"
            style={{ accentColor: colors.primary }}
          />
          <span>
            <span className="font-medium">Send my refund by direct deposit</span>
            <span className="block text-sm text-slate-600">Optional. You can also give bank details at the office.</span>
          </span>
        </label>
        {values.wants_direct_deposit && (
          <div className="space-y-4 rounded-xl border border-slate-200 bg-slate-50 p-4">
            <p className="text-sm text-slate-700">Only enter bank details here, never in email or a message. They’re stored encrypted, and the office only ever sees the last four digits on screen.</p>
            <fieldset className="min-w-0">
              <legend className="text-sm font-medium text-slate-800">Account type <span className="text-red-700" aria-hidden="true">*</span></legend>
              <div className="mt-2 flex flex-wrap gap-2">
                {([['checking', 'Checking'], ['savings', 'Savings']] as const).map(([value, text]) => (
                  <label key={value} className="flex min-h-11 cursor-pointer items-center gap-2 rounded-lg border border-slate-200 bg-white px-4 text-sm text-slate-800">
                    <input
                      type="radio"
                      name="bank_account_type"
                      value={value}
                      data-field={value === 'checking' ? 'bank_account_type' : undefined}
                      checked={values.bank_account_type === value}
                      onChange={() => update('bank_account_type', value)}
                      aria-describedby={errors.bank_account_type ? `${fieldId('bank_account_type')}-error` : undefined}
                      className="h-5 w-5"
                      style={{ accentColor: colors.primary }}
                    />
                    {text}
                  </label>
                ))}
              </div>
              {errorText('bank_account_type')}
            </fieldset>
            <div className="grid gap-4 sm:grid-cols-2">
              {textField('bank_routing_number', 'Routing number', { required: true, inputMode: 'numeric', autoComplete: 'off', hint: '9 digits, printed first on a check.' })}
              {textField('bank_account_number', 'Account number', { required: true, inputMode: 'numeric', autoComplete: 'off' })}
            </div>
          </div>
        )}
      </div>
    ),
    review: (
      <div className="space-y-5">
        <IntakeSummary values={values} onEdit={goTo} />
        {textArea('comments', 'Anything else the office should know?')}
        <label className="flex min-h-11 cursor-pointer items-start gap-3 text-slate-800">
          <input
            type="checkbox"
            checked={values.notification_preference === 'email'}
            onChange={(event) => update('notification_preference', event.target.checked ? 'email' : 'none')}
            className="mt-0.5 h-5 w-5 shrink-0"
            style={{ accentColor: colors.primary }}
          />
          <span>Email me updates about my return</span>
        </label>
        <div className="rounded-xl border border-slate-200 bg-slate-50 p-4">
          <label className="flex min-h-11 cursor-pointer items-start gap-3 text-slate-900">
            <input
              type="checkbox"
              data-field="notice_acknowledged"
              checked={values.notice_acknowledged}
              onChange={(event) => update('notice_acknowledged', event.target.checked)}
              aria-invalid={errors.notice_acknowledged ? true : undefined}
              aria-describedby={errors.notice_acknowledged ? `${fieldId('notice_acknowledged')}-error` : undefined}
              className="mt-0.5 h-5 w-5 shrink-0"
              style={{ accentColor: colors.primary }}
            />
            <span>
              <span className="font-medium">I understand how my answers are used</span> <span className="text-red-700" aria-hidden="true">*</span>
              <span className="mt-1 block text-sm text-slate-700">
                {sentenceStart(siteName)} uses these answers only to prepare my taxes and contact me about them. Nothing is filed until the office reviews it with me.
              </span>
            </span>
          </label>
          {errorText('notice_acknowledged')}
        </div>
      </div>
    ),
  };

  const isLast = step === 'review';
  // Server errors with no line of their own under a field (radio questions, or the submission as a whole).
  const unslotted = inFieldOrder(Object.keys(errors).filter((field) => UNSLOTTED_FIELDS.has(field))).map((field) => [field, errors[field]] as const);
  return (
    <form key={generation} ref={formRef} noValidate onSubmit={onSubmit} autoComplete={kiosk ? 'off' : undefined} aria-labelledby={fieldId('heading')} className="min-w-0 rounded-2xl border border-slate-200 bg-white p-5 shadow-sm sm:p-8">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0">
          <p className="text-sm font-semibold text-slate-700">Step {stepIndex + 1} of {INTAKE_STEPS.length}</p>
          <h2 id={fieldId('heading')} ref={headingRef} tabIndex={-1} className="mt-1 text-xl font-semibold text-slate-900 outline-none">{INTAKE_STEPS[stepIndex][1]}</h2>
        </div>
        {kiosk && (
          <button type="button" onClick={reset} className="inline-flex min-h-11 shrink-0 items-center gap-2 self-start rounded-lg border border-slate-300 px-4 text-sm font-semibold text-slate-900 hover:bg-slate-50">
            <RotateCcw aria-hidden="true" className="h-4 w-4" />Start over
          </button>
        )}
      </div>
      <ol aria-label="Steps" className="mt-4 grid grid-cols-4 gap-2">
        {INTAKE_STEPS.map(([key, text], index) => (
          <li key={key} className="min-w-0">
            <span className="block h-1.5 rounded-full" style={{ backgroundColor: index <= stepIndex ? colors.primary : '#e2e8f0' }} aria-hidden="true" />
            <span className={`mt-1.5 hidden truncate text-xs sm:block ${index === stepIndex ? 'font-semibold text-slate-900' : 'text-slate-600'}`}>{text}</span>
            <span className="sr-only">{text}{index === stepIndex ? ' (current step)' : index < stepIndex ? ' (done)' : ''}</span>
          </li>
        ))}
      </ol>

      {step === 'about' && (
        <div className="mt-5 flex items-start gap-3 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
          <ShieldAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" />
          <p>
            <strong className="font-semibold">Don’t enter your Social Security number here.</strong>{' '}
            The office will ask for it securely when you meet.
            {businessInquiryPath && !kiosk && <> Asking about a business instead? <Link to={businessInquiryPath} className="font-semibold underline underline-offset-4">Send a business tax inquiry</Link>.</>}
          </p>
        </div>
      )}
      {sentBefore && step === 'about' && (
        <div role="status" className="mt-5 rounded-xl border border-emerald-200 bg-emerald-50 p-4 text-sm text-emerald-950">
          <p className="font-semibold">Your answers were already sent from this tab.</p>
          <p className="mt-1">You don’t need to send them again. To start an intake for someone else, fill in the form below.</p>
        </div>
      )}
      {restored && (
        <div role="status" className="mt-5 flex flex-col gap-3 rounded-xl border border-slate-300 bg-slate-50 p-4 text-sm text-slate-900 sm:flex-row sm:items-center sm:justify-between">
          <p>We kept your answers from before. For your privacy, birth dates and bank details need to be entered again.</p>
          <button type="button" onClick={reset} className="inline-flex min-h-11 shrink-0 items-center gap-2 rounded-lg px-1 font-semibold underline underline-offset-4">Start over</button>
        </div>
      )}
      {(status === 'unavailable' || status === 'too_large') && (
        <div ref={resultRef} tabIndex={-1} role="alert" className="mt-5 rounded-xl border border-slate-300 bg-slate-50 p-4 text-slate-900 outline-none focus-visible:ring-2 focus-visible:ring-slate-600">
          {status === 'too_large' ? (
            <>
              <p className="font-semibold">Your answers are too long to send.</p>
              <p className="mt-1 text-sm text-slate-700">Shorten the longer answers, like other income or comments, and try again.</p>
            </>
          ) : (
            <>
              <p className="font-semibold">We couldn’t send your answers right now.</p>
              <FallbackGuidance branding={branding} siteName={siteName} kiosk={kiosk} lead="Your answers are still here, so you can try again in a moment" />
            </>
          )}
        </div>
      )}

      {unslotted.length > 0 && (
        <div data-intake-alert tabIndex={-1} role="alert" className="mt-5 rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-900 outline-none focus-visible:ring-2 focus-visible:ring-red-600">
          <p className="font-semibold">The office couldn’t accept some answers.</p>
          <ul className="mt-1 list-disc space-y-0.5 pl-5">
            {unslotted.map(([field, message]) => <li key={field}>{message}</li>)}
          </ul>
        </div>
      )}

      <div className="mt-6">{stepContent[step]}</div>

      <div className="mt-8 flex flex-col-reverse gap-3 sm:flex-row sm:items-center sm:justify-between">
        {stepIndex > 0 ? (
          <button type="button" onClick={() => goTo(INTAKE_STEPS[stepIndex - 1][0])} className="inline-flex min-h-11 w-full items-center justify-center gap-2 rounded-lg border border-slate-300 px-5 font-semibold text-slate-900 hover:bg-slate-50 sm:w-auto">
            <ArrowLeft aria-hidden="true" className="h-5 w-5" />Back
          </button>
        ) : <p className="text-sm text-slate-600"><span className="text-red-700" aria-hidden="true">*</span> Required</p>}
        <button
          type="submit"
          disabled={status === 'sending'}
          className="inline-flex min-h-11 w-full items-center justify-center gap-2 rounded-lg px-6 py-2.5 text-base font-semibold shadow-sm transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-offset-2 disabled:cursor-wait disabled:opacity-70 motion-reduce:transition-none sm:w-auto"
          style={{ backgroundColor: colors.primary, color: colors.onPrimary, ...ring }}
        >
          {status === 'sending' && <Loader2 aria-hidden="true" className="h-5 w-5 motion-safe:animate-spin" />}
          {status === 'sending' ? 'Sending…' : isLast ? 'Send my answers' : <>Continue<ArrowRight aria-hidden="true" className="h-5 w-5" /></>}
        </button>
      </div>
    </form>
  );
}

function IntakeSummary({ values, onEdit }: { values: IntakeValues; onEdit: (step: IntakeStep) => void }): ReactElement {
  const yesNo = (value: YesNo): string => (value === 'yes' ? 'Yes' : value === 'no' ? 'No' : 'Not answered');
  const filing = FILING_STATUSES.find(([key]) => key === values.filing_status)?.[1] ?? 'Not sure yet';
  const dependents = values.dependents.filter((item) => item.name.trim());
  const sections: Array<[IntakeStep, string, Array<[string, string]>]> = [
    ['about', 'About you', [
      ['Name', `${values.first_name.trim()} ${values.last_name.trim()}`.trim()],
      ['Email', values.email.trim()],
      ['Phone', values.phone.trim() || 'Not given'],
      ['Date of birth', values.date_of_birth ? 'Entered' : 'Not given'],
    ]],
    ['household', 'Household', [
      ['Tax year', values.tax_year],
      ['Filing status', filing],
      ...(hasSpouse(values) ? [['Spouse', values.spouse_name.trim() || 'Not given'] as [string, string]] : []),
      ['Dependents', dependents.length > 0 ? dependents.map((item) => item.name.trim()).join(', ') : 'None listed'],
    ]],
    ['income', 'Income and refund', [
      ['Filed last year', yesNo(values.has_prior_year_return)],
      ['Cryptocurrency', yesNo(values.has_crypto_transactions)],
      ['Refund', values.wants_direct_deposit ? `Direct deposit to the account ending ${values.bank_account_number.replace(/\D/g, '').slice(-4)}` : 'No direct deposit'],
    ]],
  ];
  return (
    <div className="space-y-3">
      {sections.map(([step, title, rows]) => (
        <section key={step} aria-label={title} className="rounded-xl border border-slate-200 p-4">
          <div className="flex items-center justify-between gap-3">
            <h3 className="font-semibold text-slate-900">{title}</h3>
            <button type="button" onClick={() => onEdit(step)} aria-label={`Edit ${title.toLowerCase()}`} className="inline-flex min-h-11 items-center rounded-lg px-3 text-sm font-semibold text-slate-900 underline underline-offset-4 hover:bg-slate-100">
              Edit
            </button>
          </div>
          <dl className="mt-2 grid gap-2 text-sm sm:grid-cols-2">
            {rows.map(([term, detail]) => (
              <div key={term} className="min-w-0">
                <dt className="text-slate-600">{term}</dt>
                <dd className="break-words font-medium text-slate-900">{detail}</dd>
              </div>
            ))}
          </dl>
        </section>
      ))}
    </div>
  );
}
