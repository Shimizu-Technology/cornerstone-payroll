import { useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { CheckCircle2, Mail, MapPin, Phone, ShieldAlert, Clock, Loader2 } from 'lucide-react';
import { DEFAULT_SUBMIT_LABELS, EMPTY_VALUES, ENTITY_TYPES, requiredFields, SERVICES, validateInquiry, type InquiryValues } from './inquiry-fields';
import { submitWebsiteForm, type WebsiteFormValues } from './submit-website-form';
import type { WebsiteBranding, WebsiteFormKind, WebsiteTemplateKey } from './types';
import { hasDirectContact, safeEmailHref, safePhoneHref, sentenceStart, type SiteColors } from './site-data';

const TOO_LONG = 'Your message is too long to send. Shorten it and try again.';

type Status = 'idle' | 'sending' | 'received' | 'unavailable';

const FIELD_ORDER = ['name', 'email', 'phone', 'business_name', 'entity_type', 'services', 'tax_year', 'topic', 'subject', 'message', 'preferred_contact'];

interface InquiryFormProps {
  topics?: string[];
  formKind: WebsiteFormKind;
  heading?: string;
  intro?: string;
  submitLabel?: string;
  branding: WebsiteBranding;
  siteName: string;
  colors: SiteColors;
  sourcePath: string;
  template: WebsiteTemplateKey;
}

export function InquiryForm({ topics, formKind, heading, intro, submitLabel, branding, siteName, colors, sourcePath, template }: InquiryFormProps): ReactElement {
  const formId = useId();
  const [values, setValues] = useState<InquiryValues>(EMPTY_VALUES);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [status, setStatus] = useState<Status>('idle');
  const taxWarning = template === 'accounting_tax_firm' || formKind === 'business_tax_inquiry';
  const [sensitiveRemoved, setSensitiveRemoved] = useState(false);
  const formRef = useRef<HTMLFormElement>(null);
  const resultRef = useRef<HTMLDivElement>(null);
  const fieldId = (name: string): string => `${formId}-${name}`;

  const update = (name: keyof InquiryValues, value: string): void => {
    setValues((current) => ({ ...current, [name]: value }));
    if (errors[name]) setErrors((current) => Object.fromEntries(Object.entries(current).filter(([key]) => key !== name)));
  };

  const focusFirstError = (found: Record<string, string>): void => {
    const first = FIELD_ORDER.find((name) => found[name]);
    if (!first) return;
    requestAnimationFrame(() => formRef.current?.querySelector<HTMLElement>(`[data-field="${first}"]`)?.focus());
  };

  const onSubmit = async (event: FormEvent<HTMLFormElement>): Promise<void> => {
    event.preventDefault();
    if (status === 'sending') return;
    const found = validateInquiry(formKind, values);
    setErrors(found);
    if (Object.keys(found).length > 0) {
      focusFirstError(found);
      return;
    }

    setStatus('sending');
    const payload: WebsiteFormValues = { form_kind: formKind, source_path: sourcePath, name: values.name.trim(), email: values.email.trim() };
    for (const [key, value] of Object.entries(values)) {
      const cleaned = Array.isArray(value) ? value : value?.trim();
      if (cleaned && cleaned.length > 0 && !(key in payload)) Object.assign(payload, { [key]: cleaned });
    }
    const result = await submitWebsiteForm(payload);
    if (result.kind === 'received') {
      setSensitiveRemoved(result.sensitiveDataRemoved);
      setStatus('received');
      requestAnimationFrame(() => resultRef.current?.focus());
    } else if (result.kind === 'invalid' || result.kind === 'too_large') {
      const found = result.kind === 'invalid' ? result.errors : { message: TOO_LONG };
      setErrors(found);
      setStatus('idle');
      focusFirstError(found);
    } else {
      setStatus('unavailable');
      requestAnimationFrame(() => resultRef.current?.focus());
    }
  };

  if (status === 'received') {
    return (
      <div ref={resultRef} tabIndex={-1} role="status" className="rounded-2xl border border-emerald-200 bg-emerald-50 p-6 outline-none focus-visible:ring-2 focus-visible:ring-emerald-600 sm:p-8">
        <div className="flex items-start gap-3">
          <CheckCircle2 aria-hidden="true" className="mt-0.5 h-6 w-6 shrink-0 text-emerald-700" />
          <div className="min-w-0">
            <h3 className="text-lg font-semibold text-emerald-950">Thanks, we got your message</h3>
            <p className="mt-1 text-emerald-900">{sentenceStart(siteName)} will reply within one business day using the contact details you gave.</p>
            {sensitiveRemoved && (
              <p className="mt-3 text-sm text-emerald-900">
                {taxWarning ? 'For your safety, we removed what looked like a Social Security, tax ID, or bank number before saving your message.' : 'We removed sensitive numbers before saving your message.'}
              </p>
            )}
          </div>
        </div>
        <button
          type="button"
          onClick={() => { setValues(EMPTY_VALUES); setStatus('idle'); setSensitiveRemoved(false); }}
          className="mt-5 inline-flex min-h-11 items-center rounded-lg px-1 text-sm font-semibold text-emerald-900 underline underline-offset-4"
        >
          Send another message
        </button>
      </div>
    );
  }

  const input = 'mt-1.5 block min-h-11 w-full min-w-0 rounded-lg border border-slate-300 bg-white px-3 py-2 text-base text-slate-900 shadow-sm placeholder:text-slate-500 focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-offset-1';
  const errorText = (name: string): ReactElement | null => errors[name]
    ? <p id={`${fieldId(name)}-error`} className="mt-1 text-sm text-red-700">{errors[name]}</p>
    : null;
  const describedBy = (name: string, hint?: string): string | undefined =>
    [hint, errors[name] ? `${fieldId(name)}-error` : undefined].filter(Boolean).join(' ') || undefined;
  const required = requiredFields(formKind);
  const label = (name: keyof InquiryValues, text: string): ReactElement => (
    <label htmlFor={fieldId(name)} className="block text-sm font-medium text-slate-800">
      {text}
      {required.includes(name) ? <span className="text-red-700" aria-hidden="true"> *</span> : <span className="font-normal text-slate-600"> (optional)</span>}
    </label>
  );
  const textField = (name: keyof InquiryValues, text: string, type = 'text', autoComplete?: string, hint?: string): ReactElement => (
    <div className="min-w-0">
      {label(name, text)}
      <input
        id={fieldId(name)}
        data-field={name}
        name={name}
        type={type}
        autoComplete={autoComplete}
        value={String(values[name] ?? '')}
        onChange={(event) => update(name, event.target.value)}
        required={required.includes(name)}
        aria-invalid={errors[name] ? true : undefined}
        aria-describedby={describedBy(name, hint)}
        className={input}
        style={{ ['--tw-ring-color' as string]: colors.primary }}
      />
      {errorText(name)}
    </div>
  );

  const reminderId = taxWarning ? fieldId('reminder') : undefined;
  const businessNameLabel = formKind === 'business_tax_inquiry' ? 'Business name'
    : template === 'employer_business' ? 'Business or event name' : 'Business or organization name';
  const messageLabel = formKind === 'contact' ? 'How can we help?' : formKind === 'interest' ? 'What are you interested in?' : 'Anything else we should know?';

  return (
    <form ref={formRef} noValidate onSubmit={(event) => { void onSubmit(event); }} aria-labelledby={heading ? fieldId('heading') : undefined} className="min-w-0 rounded-2xl border border-slate-200 bg-white p-5 shadow-sm sm:p-8">
      {heading && <h3 id={fieldId('heading')} className="text-xl font-semibold text-slate-900">{heading}</h3>}
      {intro && <p className="mt-1 text-slate-700">{intro}</p>}

      {taxWarning && <div id={reminderId} className="mt-5 flex items-start gap-3 rounded-xl border border-amber-300 bg-amber-50 p-4 text-sm text-amber-950">
        <ShieldAlert aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-amber-700" />
        <p>
          <strong className="font-semibold">Please don't include Social Security numbers, EINs, or bank account numbers.</strong>{' '}
          This form isn't the place for them. If we need them, we'll ask you to share them securely later.
        </p>
      </div>}

      {status === 'unavailable' && (
        <div ref={resultRef} tabIndex={-1} role="alert" className="mt-5 rounded-xl border border-slate-300 bg-slate-50 p-4 text-slate-900 outline-none focus-visible:ring-2 focus-visible:ring-slate-600">
          <p className="font-semibold">We couldn't send your message right now.</p>
          <FallbackGuidance branding={branding} siteName={siteName} lead="Your answers are still here, so you can try again in a few minutes" />
        </div>
      )}

      <div className="mt-6 grid gap-5 sm:grid-cols-2">
        {textField('name', 'Your name', 'text', 'name')}
        {textField('email', 'Email', 'email', 'email')}
        {textField('phone', 'Phone', 'tel', 'tel')}
        {formKind !== 'contact' && textField('business_name', businessNameLabel, 'text', 'organization')}
        {formKind !== 'business_tax_inquiry' && !!topics?.length && (
          <div className="min-w-0">
            {label('topic', 'Topic')}
            <select
              id={fieldId('topic')}
              data-field="topic"
              name="topic"
              value={values.topic}
              onChange={(event) => update('topic', event.target.value)}
              aria-invalid={errors.topic ? true : undefined}
              aria-describedby={describedBy('topic')}
              className={input}
            >
              <option value="">Choose a topic</option>
              {topics.map((topic, i) => <option key={i}>{topic}</option>)}
            </select>
            {errorText('topic')}
          </div>
        )}
        {formKind === 'contact' && textField('subject', 'Subject')}
        {formKind === 'business_tax_inquiry' && (
          <div className="min-w-0">
            {label('entity_type', 'Business type')}
            <select
              id={fieldId('entity_type')}
              data-field="entity_type"
              name="entity_type"
              value={values.entity_type}
              onChange={(event) => update('entity_type', event.target.value)}
              aria-invalid={errors.entity_type ? true : undefined}
              aria-describedby={describedBy('entity_type')}
              className={input}
            >
              <option value="">Choose one</option>
              {ENTITY_TYPES.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
            </select>
            {errorText('entity_type')}
          </div>
        )}
        {formKind === 'business_tax_inquiry' && textField('tax_year', 'Tax year', 'text', 'off', undefined)}
      </div>

      {formKind === 'business_tax_inquiry' && (
        <fieldset className="mt-5 min-w-0">
          <legend className="text-sm font-medium text-slate-800">Services you need <span className="font-normal text-slate-600">(optional)</span></legend>
          <div className="mt-2 grid gap-2 sm:grid-cols-2">
            {SERVICES.map(([value, text]) => (
              <label key={value} className="flex min-h-11 cursor-pointer items-center gap-3 rounded-lg border border-slate-200 px-3 text-sm text-slate-800 hover:bg-slate-50">
                <input
                  type="checkbox"
                  name="services"
                  value={value}
                  data-field={value === SERVICES[0][0] ? 'services' : undefined}
                  checked={values.services.includes(value)}
                  onChange={(event) => setValues((current) => ({
                    ...current,
                    services: event.target.checked ? [...current.services, value] : current.services.filter((item) => item !== value),
                  }))}
                  className="h-5 w-5 shrink-0"
                  style={{ accentColor: colors.primary }}
                />
                <span className="min-w-0">{text}</span>
              </label>
            ))}
          </div>
          {errorText('services')}
        </fieldset>
      )}

      <div className="mt-5 min-w-0">
        {label('message', messageLabel)}
        <textarea
          id={fieldId('message')}
          data-field="message"
          name="message"
          rows={5}
          maxLength={5000}
          value={values.message}
          onChange={(event) => update('message', event.target.value)}
          required={required.includes('message')}
          aria-invalid={errors.message ? true : undefined}
          aria-describedby={describedBy('message', reminderId)}
          className={input}
        />
        {errorText('message')}
      </div>

      {formKind === 'business_tax_inquiry' && (
        <fieldset className="mt-5 min-w-0" aria-invalid={errors.preferred_contact ? true : undefined} aria-describedby={describedBy('preferred_contact')}>
          <legend className="text-sm font-medium text-slate-800">Best way to reach you <span className="font-normal text-slate-600">(optional)</span></legend>
          <div className="mt-2 flex flex-wrap gap-2">
            {[['email', 'Email'], ['phone', 'Phone']].map(([value, text]) => (
              <label key={value} className="flex min-h-11 cursor-pointer items-center gap-2 rounded-lg border border-slate-200 px-4 text-sm text-slate-800 hover:bg-slate-50">
                <input
                  type="radio"
                  name="preferred_contact"
                  value={value}
                  data-field={value === 'email' ? 'preferred_contact' : undefined}
                  checked={values.preferred_contact === value}
                  onChange={() => update('preferred_contact', value)}
                  className="h-5 w-5"
                  style={{ accentColor: colors.primary }}
                />
                {text}
              </label>
            ))}
          </div>
          {errorText('preferred_contact')}
        </fieldset>
      )}

      {/* Spam trap: people never see or fill this field. */}
      <div aria-hidden="true" className="absolute -left-[10000px] h-px w-px overflow-hidden">
        <label htmlFor={fieldId('website_url')}>Leave this field empty</label>
        <input
          id={fieldId('website_url')}
          name="website_url"
          type="text"
          tabIndex={-1}
          autoComplete="off"
          value={values.website_url}
          onChange={(event) => update('website_url', event.target.value)}
        />
      </div>

      <div className="mt-6 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <p className="text-sm text-slate-600"><span className="text-red-700" aria-hidden="true">*</span> Required</p>
        <button
          type="submit"
          disabled={status === 'sending'}
          className="inline-flex min-h-11 w-full items-center justify-center gap-2 rounded-lg px-6 py-2.5 text-base font-semibold shadow-sm transition-opacity hover:opacity-90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-offset-2 disabled:cursor-wait disabled:opacity-70 motion-reduce:transition-none sm:w-auto"
          style={{ backgroundColor: colors.primary, color: colors.onPrimary, ['--tw-ring-color' as string]: colors.primary }}
        >
          {status === 'sending' && <Loader2 aria-hidden="true" className="h-5 w-5 motion-safe:animate-spin" />}
          {status === 'sending' ? 'Sending…' : submitLabel || DEFAULT_SUBMIT_LABELS[formKind]}
        </button>
      </div>
    </form>
  );
}

/**
 * What to do when a form can't be sent: the office's phone and email when the
 * site has them (as plain text on a kiosk, which never links out), or plain
 * guidance with no dangling colon when it has neither.
 */
export function FallbackGuidance({ branding, siteName, lead, kiosk = false }: {
  branding: WebsiteBranding; siteName: string; lead: string; kiosk?: boolean;
}): ReactElement {
  if (kiosk) {
    return (
      <>
        <p className="mt-1 text-sm text-slate-700">{lead}, or let the front desk know so they can help.</p>
        {hasDirectContact(branding) && <FallbackContact branding={branding} linked={false} />}
      </>
    );
  }
  if (!hasDirectContact(branding)) return <p className="mt-1 text-sm text-slate-700">{lead}, or contact {siteName} directly.</p>;
  return (
    <>
      <p className="mt-1 text-sm text-slate-700">{lead}, or reach {siteName} directly:</p>
      <FallbackContact branding={branding} />
    </>
  );
}

/** The office's contact details. linked={false} shows them as text, for a kiosk that must never open the phone or mail app. */
export function FallbackContact({ branding, linked = true }: { branding: WebsiteBranding; linked?: boolean }): ReactElement {
  const phoneHref = linked ? safePhoneHref(branding.contact_phone) : null;
  const emailHref = linked ? safeEmailHref(branding.contact_email) : null;
  const linkClass = 'inline-flex min-h-11 min-w-0 items-center gap-2 break-all font-semibold text-slate-900 underline underline-offset-4';
  const textClass = 'flex min-w-0 items-start gap-2 break-all py-1 font-semibold text-slate-900';
  return (
    <ul className="mt-3 space-y-1 text-sm">
      {branding.contact_phone && (
        <li>
          {phoneHref
            ? <a href={phoneHref} className={linkClass}><Phone aria-hidden="true" className="h-4 w-4 shrink-0" />Call {branding.contact_phone}</a>
            : <span className={textClass}><Phone aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />Call {branding.contact_phone}</span>}
        </li>
      )}
      {branding.contact_email && (
        <li>
          {emailHref
            ? <a href={emailHref} className={linkClass}><Mail aria-hidden="true" className="h-4 w-4 shrink-0" />Email {branding.contact_email}</a>
            : <span className={textClass}><Mail aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />Email {branding.contact_email}</span>}
        </li>
      )}
      {branding.address && (
        <li className="flex items-start gap-2 py-1 text-slate-700"><MapPin aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />{branding.address}</li>
      )}
      {branding.business_hours && (
        <li className="flex items-start gap-2 py-1 text-slate-700"><Clock aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />{branding.business_hours}</li>
      )}
    </ul>
  );
}
