import { useEffect, useId, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Mail } from 'lucide-react';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { cleanEmailInput, pasteCleanEmail } from '@/lib/email-input';
import { invitationNotSent, invitationOutcomeMessage } from '@/lib/invitationOutcome';
import { existingLoginHref, inviteEmailClash, type ExistingLogin } from '@/lib/invite-email-clash';
import { ApiError, clientInvitesApi, type ClientInviteAccess } from '@/services/api';
import { SUPPORT_SESSION_ACCESS_NOTE } from '@/lib/support-session';

type Field = 'name' | 'email' | 'access';
type FieldErrors = Partial<Record<Field, string>>;

/** Approving is named only where this client approves each payroll. */
function accessOptions(approvalRequired: boolean): { value: ClientInviteAccess; label: string; hint: string }[] {
  return [
    approvalRequired
      ? { value: 'manager', label: 'Can send files and approve', hint: 'Sends payroll files and messages, asks for staff changes, and approves payroll.' }
      : { value: 'manager', label: 'Can send files', hint: 'Sends payroll files and messages, and asks for staff changes.' },
    { value: 'viewer', label: 'Can only look', hint: 'Sees payroll, staff and reports. Can’t change anything.' },
  ];
}

const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

function checkFields(name: string, email: string, access: ClientInviteAccess | null): FieldErrors {
  const errors: FieldErrors = {};
  if (!name.trim()) errors.name = 'Enter their name.';
  if (!email) errors.email = 'Enter their email address.';
  else if (!EMAIL_PATTERN.test(email)) errors.email = 'Enter an email address like name@example.com.';
  if (!access) errors.access = 'Choose what they can do.';
  return errors;
}

function serverFieldErrors(err: unknown): FieldErrors {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return {};
  const raw = (err.data as { field_errors?: unknown }).field_errors;
  if (!raw || typeof raw !== 'object') return {};
  const errors: FieldErrors = {};
  for (const field of ['name', 'email', 'access'] as const) {
    const value = (raw as Record<string, unknown>)[field];
    if (typeof value === 'string' && value) errors[field] = value;
  }
  return errors;
}

interface SentInvite { name: string; email: string; personId: number; notSent: string | null; queued: boolean }

/**
 * "Invite someone" on a client's overview page (#1577): the person's name,
 * email and what they can do. The server decides the rest: a client login
 * for this one client.
 */
export function ClientInviteCard({ companyId, companyName, approvalRequired, supportSession = false }: {
  companyId: number; companyName: string; approvalRequired: boolean;
  /** View As or Sign in as: the card says why there's no Invite button. */
  supportSession?: boolean;
}): ReactElement {
  const accessChoices = accessOptions(approvalRequired);
  const headingId = useId();
  const nameId = useId();
  const emailId = useId();
  const accessId = useId();
  const nameRef = useRef<HTMLInputElement>(null);
  const emailRef = useRef<HTMLInputElement>(null);
  const accessRef = useRef<HTMLInputElement>(null);
  const openRef = useRef<HTMLButtonElement>(null);
  const resultRef = useRef<HTMLParagraphElement>(null);

  const [open, setOpen] = useState(false);
  const [name, setName] = useState('');
  const [email, setEmail] = useState('');
  const [access, setAccess] = useState<ClientInviteAccess | null>(null);
  const [errors, setErrors] = useState<FieldErrors>({});
  const [existing, setExisting] = useState<ExistingLogin | null>(null);
  const [formError, setFormError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [sent, setSent] = useState<SentInvite | null>(null);
  // Where focus goes once the form is usable again after a send.
  const [focusAfterSend, setFocusAfterSend] = useState<FieldErrors | 'result' | null>(null);

  const focusFirst = (fieldErrors: FieldErrors): void => {
    const target = fieldErrors.name ? nameRef : fieldErrors.email ? emailRef : fieldErrors.access ? accessRef : null;
    target?.current?.focus();
  };

  useEffect(() => {
    if (saving || !focusAfterSend) return;
    if (focusAfterSend === 'result') resultRef.current?.focus();
    else focusFirst(focusAfterSend);
    setFocusAfterSend(null);
  }, [saving, focusAfterSend]);

  // A different address drops the answer about the old one, and its link.
  const changeEmail = (value: string): void => {
    setEmail(value);
    setExisting(null);
    setErrors((current) => (current.email ? { ...current, email: undefined } : current));
  };

  const reset = (): void => {
    setName('');
    setEmail('');
    setAccess(null);
    setErrors({});
    setExisting(null);
    setFormError(null);
  };

  const openForm = (): void => {
    setSent(null);
    setOpen(true);
    requestAnimationFrame(() => nameRef.current?.focus());
  };

  const cancel = (): void => {
    reset();
    setOpen(false);
    requestAnimationFrame(() => openRef.current?.focus());
  };

  const submit = async (event: FormEvent<HTMLFormElement>): Promise<void> => {
    event.preventDefault();
    if (saving) return;
    const cleanEmail = cleanEmailInput(email);
    setEmail(cleanEmail);
    setExisting(null);
    setFormError(null);
    const fieldErrors = checkFields(name, cleanEmail, access);
    setErrors(fieldErrors);
    if (Object.keys(fieldErrors).length > 0 || !access) {
      focusFirst(fieldErrors);
      return;
    }

    setSaving(true);
    try {
      const response = await clientInvitesApi.create(companyId, { name: name.trim(), email: cleanEmail, access });
      const notSent = invitationNotSent(response) || response.invitation_delivery_status === 'not_requested' || response.invitation_delivery_status === 'captured'
        ? invitationOutcomeMessage(response, 'Users & access') || 'The invitation email didn’t go out. Resend it from Users & access.'
        : null;
      // "queued": the email is waiting to go out, so it isn't called sent yet.
      setSent({ name: response.data.name || name.trim(), email: cleanEmail, personId: response.data.id, notSent,
        queued: response.invitation_delivery_status === 'queued' });
      reset();
      setOpen(false);
      setFocusAfterSend('result');
    } catch (err) {
      const clash = inviteEmailClash(err);
      if (clash) {
        setErrors({ email: clash.message });
        setExisting(clash.existing);
        setFocusAfterSend({ email: clash.message });
        return;
      }
      const fromServer = serverFieldErrors(err);
      if (Object.keys(fromServer).length > 0) {
        setErrors(fromServer);
        setFocusAfterSend(fromServer);
        return;
      }
      setFormError(err instanceof Error && err.message ? err.message : 'The invitation didn’t go out. Try again.');
    } finally {
      setSaving(false);
    }
  };

  const accessErrorId = `${accessId}-error`;

  return (
    <Card role="region" aria-labelledby={headingId}>
      <CardHeader>
        <h2 id={headingId} className="font-display text-lg font-bold text-neutral-950">Who can sign in for {companyName}</h2>
        <p className="mt-1 text-sm text-neutral-600">Invite someone from this business, like the office manager. They get an email to set up their sign-in.</p>
      </CardHeader>
      <CardContent className="space-y-4">
        {sent && (
          <div className="rounded-lg border border-success-200 bg-success-50 p-3 text-sm text-success-900">
            <p ref={resultRef} tabIndex={-1} role="status" className="font-semibold outline-none">
              {sent.notSent ? `${sent.name} can sign in once the email goes out.`
                : sent.queued ? `Invitation queued for ${sent.email}.` : `Invitation sent to ${sent.email}.`}
            </p>
            <p className="mt-1">
              {sent.notSent ?? `${sent.queued ? 'It goes out in a minute or two. Then ' : ''}${sent.name} gets an email from Cornerstone Payroll with a button to set up their sign-in. The link works once.`}
            </p>
            <Link to={existingLoginHref({ id: sent.personId, name: sent.name, email: sent.email })} className="mt-2 inline-flex min-h-11 items-center font-semibold text-primary-800 underline">
              See {sent.name} in Users &amp; access
            </Link>
          </div>
        )}

        {supportSession ? (
          <p role="note" className="rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-800">{SUPPORT_SESSION_ACCESS_NOTE}</p>
        ) : !open ? (
          <Button ref={openRef} className="w-full sm:w-auto" onClick={openForm}>
            <Mail className="mr-2 h-4 w-4" aria-hidden="true" />
            {sent ? 'Invite someone else' : 'Invite someone'}
          </Button>
        ) : (
          <form noValidate onSubmit={(event) => { void submit(event); }} className="space-y-4" aria-label={`Invite someone to ${companyName}`}>
            <div className="grid gap-4 sm:grid-cols-2">
              <Input
                ref={nameRef}
                id={nameId}
                label="Their name"
                autoComplete="off"
                value={name}
                onChange={(event) => setName(event.target.value)}
                error={errors.name}
                disabled={saving}
              />
              <div>
                <Input
                  ref={emailRef}
                  id={emailId}
                  label="Their email"
                  type="email"
                  inputMode="email"
                  autoComplete="off"
                  autoCapitalize="none"
                  spellCheck={false}
                  value={email}
                  onChange={(event) => changeEmail(event.target.value)}
                  onPaste={(event) => pasteCleanEmail(event, changeEmail)}
                  error={errors.email}
                  disabled={saving}
                />
                {existing && (
                  <Link to={existingLoginHref(existing)} className="mt-1 inline-flex min-h-11 items-center text-sm font-semibold text-primary-800 underline">
                    See {existing.name || existing.email} in Users &amp; access
                  </Link>
                )}
              </div>
            </div>

            <fieldset aria-describedby={errors.access ? accessErrorId : undefined}>
              <legend className={FIELD_LABEL}>What can they do?</legend>
              <div className="mt-2 grid gap-2 sm:grid-cols-2">
                {accessChoices.map((option, index) => (
                  <label
                    key={option.value}
                    className={`flex min-h-11 cursor-pointer items-start gap-3 rounded-lg border p-3 text-sm has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-primary-600 ${
                      access === option.value ? 'border-primary-500 bg-primary-50' : errors.access ? 'border-danger-300' : 'border-neutral-200'
                    }`}
                  >
                    <input
                      ref={index === 0 ? accessRef : undefined}
                      type="radio"
                      name={accessId}
                      value={option.value}
                      checked={access === option.value}
                      aria-describedby={errors.access ? accessErrorId : undefined}
                      aria-invalid={errors.access ? 'true' : undefined}
                      onChange={() => { setAccess(option.value); setErrors((current) => ({ ...current, access: undefined })); }}
                      disabled={saving}
                      className="mt-0.5 h-4 w-4 shrink-0 accent-primary-600"
                    />
                    <span>
                      <span className="block font-semibold text-neutral-950">{option.label}</span>
                      <span className="block text-neutral-600">{option.hint}</span>
                    </span>
                  </label>
                ))}
              </div>
              {errors.access && <p id={accessErrorId} className="mt-1.5 text-sm text-danger-600">{errors.access}</p>}
            </fieldset>

            {formError && <p role="alert" className="text-sm text-danger-700">{formError}</p>}

            <div className="flex flex-col gap-2 sm:flex-row">
              <Button type="submit" loading={saving} className="w-full sm:w-auto">Send invitation</Button>
              <Button type="button" variant="ghost" onClick={cancel} disabled={saving} className="w-full sm:w-auto">Cancel</Button>
            </div>
          </form>
        )}
      </CardContent>
    </Card>
  );
}
