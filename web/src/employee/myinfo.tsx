import { sentenceStart } from '@/lib/firmName';
// My info: the employee's own contact details (M4-7, D4).
// - Mobile phone, personal email and emergency contacts apply right away,
//   after the person confirms it's them (step-up, M4-1).
// - A home address change is a request the company approves.
// - Legal name and SSN stay with the payroll firm.
// Former employees and view-only "Sign in as" see everything read-only.
import { useCallback, useEffect, useId, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { BadgeCheck, KeyRound, LogOut, Pencil, Plus, ShieldCheck, Trash2, UserRound } from 'lucide-react';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE, EmployeeApiError, StepUpCancelledError } from './api';
import { HOME_ADDRESS_ANCHOR } from './askedFor';
import { AskedForCard } from './askedForCards';
import { askManager, companyFor, type EmployeeBrand } from './brand';
import { contractorWording } from './contractor-wording';
import type { Address, AddressRequest, EmergencyContact, EmployeeProfile } from './contracts';
import { usePayrollFirmName, useBrand, useEmployeeAuth, useIsContractor, useReadySession } from './contexts';
import { DeliveryConsentSection } from './consent';
import { useDeliveryConsents } from './deliveryConsents';
import { MyJobCard } from './job';
import { PayStubDeliveryChoice } from './paperless';
import { formatPhone } from '@/lib/display-phone';
import { addressLines, longDate } from './format';
import { useSignOut } from './hooks';
import { changeKioskPin, generateKioskPin, guamDate, guamTime, kioskPinProblems, loadKioskPin, WEAK_PIN_HINT, type KioskPinProblems, type KioskPinStatus } from './kiosk-pin';
import { securityLinkState } from './routing';
import { SECURITY_PATH } from './security';
import { Card, Chip, EmpButton, EmpButtonLink, Field, FormMessage, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { isSessionError, useEmployeeData } from './useEmployeeData';
import { useProfile, type ProfileData } from './useProfile';
import { HideAmountsToggle, ReviewerNote } from './HideAmounts';
import { useWhoToTell } from './helpContacts';
import { Link, useLocation } from 'react-router';
import { focusHeadingOnNextScreen } from './focus';

const PHONE_DIGITS = /^\+?[\d\s().-]+$/;
const EMAIL = /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/;
const STATE_CODE = /^[A-Z]{2}$/;
const ZIP = /^\d{5}(?:-\d{4})?$/;

function phoneProblem(phone: string): string | null {
  const digits = phone.replace(/\D/g, '');
  if (!phone.trim()) return 'Enter a phone number.';
  return PHONE_DIGITS.test(phone.trim()) && digits.length >= 7 && digits.length <= 15 ? null : 'Enter a phone number with 7 to 15 digits.';
}

function emailProblem(email: string): string | null {
  if (!email.trim()) return 'Enter an email address.';
  return EMAIL.test(email.trim()) ? null : 'Enter an email address like name@example.com.';
}

/** What a failed change says. It never says whether anyone else's record exists. */
function changeMessage(error: unknown, what: string): string {
  if (error instanceof StepUpCancelledError) return `Not saved. To save your ${what}, confirm it's you.`;
  if (error instanceof EmployeeApiError) {
    switch (error.kind) {
      case 'practice_sign_in_change': return `Not saved. You're practicing, so this person's ${what} can't be changed here.`;
      case 'email_code_daily_limit': return 'Too many verification tries today. Try again tomorrow.';
      case 'emergency_contact_limit': return 'You can save up to five emergency contacts.';
      case 'personal_email_required': return 'Use a personal email address that only you can access.';
      case 'invalid': return `Check your ${what} and try again.`;
      case 'address_on_file_changed': return 'Your address on file was updated after you sent this request. Cancel this request, then send a new one if your address still needs to change.';
      case 'conflict': return 'A change is already being reviewed. Try again after it is decided.';
      case 'offline': return "You're offline. Connect to Wi-Fi or data, then try again.";
      case 'network': return "We couldn't reach the server. Check your Wi-Fi or signal, then try again.";
      case 'rate_limited': return 'Too many tries. Wait a minute, then try again.';
      case 'employee_app_unavailable': return EMPLOYEE_APP_UNAVAILABLE_MESSAGE;
      default: break;
    }
  }
  return `Couldn't save your ${what}. Try again in a minute.`;
}

interface Change {
  run: <T>(what: string, attempt: () => Promise<T>) => Promise<T | null>;
  saving: boolean;
  error: string | null;
  /** The change needs two-step sign-in set up first (staff and client logins that are also employees). */
  needsTwoStep: boolean;
}

/**
 * Runs one change: step-up first if the API asks for it, then the change.
 * Returns the result, or null after showing why it didn't save.
 */
function useChange(): Change {
  const { stepUp } = useEmployeeAuth();
  const { reportError } = useReadySession();
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);
  const [error, setError] = useState<string | null>(null);
  const [needsTwoStep, setNeedsTwoStep] = useState(false);
  const run = async <T,>(what: string, attempt: () => Promise<T>): Promise<T | null> => {
    if (savingRef.current) return null;
    savingRef.current = true;
    setSaving(true);
    setError(null);
    setNeedsTwoStep(false);
    try {
      return await stepUp(attempt);
    } catch (failure) {
      if (failure instanceof EmployeeApiError && failure.kind === 'mfa_enrollment_required') {
        setNeedsTwoStep(true);
        setError(`Not saved. To change your ${what}, set up two-step sign-in first.`);
      } else if (isSessionError(failure)) {
        // An ended link or session, or a sign-in that needs its second step: the session's screens, as everywhere else.
        reportError(failure);
      } else {
        setError(changeMessage(failure, what));
      }
      return null;
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };
  return { run, saving, error, needsTwoStep };
}

function ChangeProblem({ change }: { change: Change }): ReactElement | null {
  const { openAccountSettings } = useEmployeeAuth();
  if (!change.error) return null;
  return (
    <FormMessage tone="bad">
      <p>{change.error}</p>
      {change.needsTwoStep && <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={openAccountSettings}>Set up two-step sign-in</EmpButton>}
    </FormMessage>
  );
}

function StepUpNote(): ReactElement {
  return (
    <p className="emp-hint emp-inline-icon">
      <ShieldCheck aria-hidden="true" className="size-5 shrink-0" />
      To keep your account safe, we'll ask you to confirm it's you before saving.
    </p>
  );
}

function FormButtons({ saving, label, onCancel, extra }: { saving: boolean; label: string; onCancel: () => void; extra?: ReactNode }): ReactElement {
  return (
    <div className="emp-form-buttons">
      <EmpButton type="submit" disabled={saving} aria-busy={saving}>{saving ? 'Saving…' : label}</EmpButton>
      {extra}
      <EmpButton variant="quiet" onClick={onCancel} disabled={saving}>Cancel</EmpButton>
    </div>
  );
}

interface ProfileProps {
  profile: EmployeeProfile;
  onSaved: (profile: EmployeeProfile, message: string) => void;
  editable: boolean;
  /** The confirmation for the last change made in this card, shown where the person is looking. */
  notice: string | null;
}

function SavedNotice({ notice }: { notice: string | null }): ReactElement | null {
  return notice ? <FormMessage tone="good">{notice}</FormMessage> : null;
}

// ---------- Phone and email ----------

function DetailRow({ label, value, badge, action }: { label: string; value: string | null; badge?: ReactNode; action?: ReactNode }): ReactElement {
  return (
    <div className="emp-detail-stack">
      <div className="emp-detail-head">
        <p className="emp-label-quiet">{label}</p>
        {action}
      </div>
      <p className="emp-detail-value">{value ?? <span className="text-neutral-500">Not added yet</span>}</p>
      {badge}
    </div>
  );
}

function ChangeButton({ onClick, label, text = 'Change' }: { onClick: () => void; label: string; text?: string }): ReactElement {
  return (
    <EmpButton variant="secondary" className="emp-btn-small" onClick={onClick} aria-label={label}>
      <Pencil aria-hidden="true" className="size-4" />{text}
    </EmpButton>
  );
}

function PhoneEditor({ profile, onSaved, onClose }: { profile: EmployeeProfile; onSaved: ProfileProps['onSaved']; onClose: () => void }): ReactElement {
  const { api, state } = useReadySession();
  const [phoneDraft, setPhone] = useState<string | null>(null);
  const phone = phoneDraft ?? profile.phone ?? '';
  const [problem, setProblem] = useState<string | null>(null);
  const change = useChange();
  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    const invalid = phoneProblem(phone);
    setProblem(invalid);
    if (invalid) return;
    const saved = await change.run('phone number', () => api.updatePhone(state.link.id, phone.trim()));
    if (saved) {
      onSaved(saved, 'Phone number saved.');
      onClose();
    }
  };
  return (
    <form className="emp-form" onSubmit={(event) => { void submit(event); }} noValidate>
      <Field label="Mobile phone" type="tel" inputMode="tel" autoComplete="tel" value={phoneDraft ?? formatPhone(profile.phone)} onChange={(e) => setPhone(e.target.value)} error={problem} autoFocus />
      <StepUpNote />
      <ChangeProblem change={change} />
      <FormButtons saving={change.saving} label="Save phone" onCancel={onClose} />
    </form>
  );
}

function EmailEditor({ profile, onSaved, onClose }: { profile: EmployeeProfile; onSaved: ProfileProps['onSaved']; onClose: () => void }): ReactElement {
  const { api, state } = useReadySession();
  const [email, setEmail] = useState(profile.email ?? '');
  const [code, setCode] = useState('');
  const [verificationId, setVerificationId] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const change = useChange();
  const sending = useChange();

  const send = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    const invalid = emailProblem(email);
    setProblem(invalid);
    if (invalid) return;
    const id = await sending.run('email', () => api.startEmailChange(state.link.id, email.trim()));
    if (id) setVerificationId(id);
  };

  const confirm = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!verificationId) return;
    if (!/^\d{4,8}$/.test(code.trim())) {
      setProblem('Enter the code from the email.');
      return;
    }
    setProblem(null);
    const saved = await change.run('email', () => api.confirmEmailChange(state.link.id, verificationId, code.trim()));
    if (saved) {
      onSaved(saved, 'Email verified and saved.');
      onClose();
    }
  };

  if (verificationId) {
    return (
      <form className="emp-form" onSubmit={(event) => { void confirm(event); }} noValidate>
        <p className="text-neutral-800">We sent a code to <strong className="break-all">{email.trim()}</strong>. Enter it here to finish.</p>
        <Field label="Code from the email" inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(e) => setCode(e.target.value)} error={problem} autoFocus />
        <ChangeProblem change={change} />
        <FormButtons saving={change.saving} label="Confirm email" onCancel={onClose} />
      </form>
    );
  }
  return (
    <form className="emp-form" onSubmit={(event) => { void send(event); }} noValidate>
      <Field
        label="Personal email"
        hint="Pay stub notices go here. Use your own email, not a shared one."
        type="email"
        inputMode="email"
        autoComplete="email"
        autoCapitalize="none"
        spellCheck={false}
        value={email}
        onChange={(e) => setEmail(e.target.value)}
        error={problem}
        autoFocus
      />
      <StepUpNote />
      <ChangeProblem change={sending} />
      <FormButtons saving={sending.saving} label="Send code" onCancel={onClose} />
    </form>
  );
}

function ContactCard({ profile, onSaved, editable, notice }: ProfileProps): ReactElement {
  const [editing, setEditing] = useState<'phone' | 'email' | null>(null);
  const emailField = useRef<HTMLDivElement>(null);
  const { hash } = useLocation();
  useEffect(() => {
    if (hash !== '#personal-email') return;
    emailField.current?.scrollIntoView?.({ block: 'center' });
    emailField.current?.focus({ preventScroll: true });
  }, [hash]);
  return (
    <Card title="Contact details">
      {!editing && <div className="mb-4 empty:hidden"><SavedNotice notice={notice} /></div>}
      <div className="emp-details-list">
        {editing === 'phone' ? <PhoneEditor profile={profile} onSaved={onSaved} onClose={() => setEditing(null)} /> : (
          <DetailRow
            label="Mobile phone"
            value={profile.phone ? formatPhone(profile.phone) : null}
            badge={profile.phone && profile.phoneConfirmed ? <Chip tone="neutral">Added by you</Chip> : undefined}
            action={editable && !editing ? <ChangeButton label="Change mobile phone" onClick={() => setEditing('phone')} /> : undefined}
          />
        )}
        <div id="personal-email" tabIndex={-1} ref={emailField}>
        {editing === 'email' ? <EmailEditor profile={profile} onSaved={onSaved} onClose={() => setEditing(null)} /> : (
          <DetailRow
            label="Personal email"
            value={profile.email}
            badge={profile.email ? profile.emailVerified ? <Chip tone="good" icon={BadgeCheck}>Verified</Chip> : <Chip tone="warn">Needs confirming</Chip> : undefined}
            action={editable && !editing ? <ChangeButton
              label={profile.email && !profile.emailVerified ? 'Confirm or change personal email' : 'Change personal email'}
              text={profile.email && !profile.emailVerified ? 'Confirm or change' : 'Change'}
              onClick={() => setEditing('email')} /> : undefined}
          />
        )}
        </div>
      </div>
    </Card>
  );
}

// ---------- Home address ----------

const EMPTY_ADDRESS: Address = { line1: '', line2: '', city: '', state: 'GU', zip: '' };

function AddressBlock({ address }: { address: Address | null }): ReactElement {
  if (!address) return <p className="text-neutral-500">Not added yet</p>;
  // Keyed by position: two lines can read the same ("PO Box 1" and "PO Box 1").
  return <address className="not-italic">{addressLines(address).map((line, index) => <span key={index} className="block">{line}</span>)}</address>;
}

function AddressForm({ initial, requestId, onSaved, onAnswered, onClose }: {
  initial: Address;
  requestId?: string;
  onSaved: ProfileProps['onSaved'];
  /** The server says the request being edited is no longer waiting. */
  onAnswered?: () => void;
  onClose: () => void;
}): ReactElement {
  const { api, state } = useReadySession();
  const brand = useBrand();
  const [address, setAddress] = useState(initial);
  const streetId = useId();
  const [problems, setProblems] = useState<Partial<Record<keyof Address, string>>>({});
  const change = useChange();
  const [answered, setAnswered] = useState(false);
  const contractor = useIsContractor();
  const set = (field: keyof Address) => (event: { target: { value: string } }): void => setAddress((a) => ({ ...a, [field]: event.target.value }));
  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    const normalizedState = address.state.trim().toUpperCase();
    const next: Partial<Record<keyof Address, string>> = {};
    if (!address.line1.trim()) next.line1 = 'Enter the street address.';
    if (!address.city.trim()) next.city = 'Enter the village or city.';
    if (!STATE_CODE.test(normalizedState)) next.state = 'Enter a 2-letter state or territory (for example, GU).';
    if (!ZIP.test(address.zip.trim())) next.zip = 'Enter a 5-digit ZIP code.';
    setProblems(next);
    if (Object.keys(next).length > 0) return;
    setAnswered(false);
    const saved = await change.run('address', () => api.requestAddressChange(state.link.id, { ...address, state: normalizedState }, requestId).catch((failure: unknown) => {
      if (requestId && failure instanceof EmployeeApiError && failure.kind === 'resource_not_found') {
        setAnswered(true);
        onAnswered?.();
      }
      throw failure;
    }));
    if (saved) {
      onSaved(saved, requestId ? 'Request updated.' : `Sent to ${companyFor(brand, contractor)}. You'll see the answer here.`);
      onClose();
    }
  };
  return (
    <form className="emp-form" onSubmit={(event) => { void submit(event); }} noValidate aria-label={requestId ? 'Edit your pending address request' : 'New home address'}>
      {requestId && <div className="space-y-1">
        <p className="font-semibold">Editing your pending request</p>
        <p className="emp-hint">The address you already asked for is filled in below.</p>
        <EmpButton variant="secondary" className="emp-btn-small" disabled={change.saving} onClick={() => {
          setAddress({ ...EMPTY_ADDRESS });
          setProblems({});
          document.getElementById(streetId)?.focus();
        }}>Start over</EmpButton>
      </div>}
      <Field id={streetId} label="Street address" autoComplete="address-line1" value={address.line1} onChange={set('line1')} error={problems.line1} autoFocus />
      <Field label="Apartment, unit or PO box (optional)" autoComplete="address-line2" value={address.line2} onChange={set('line2')} />
      <div className="emp-field-row">
        <Field label="Village or city" autoComplete="address-level2" value={address.city} onChange={set('city')} error={problems.city} className="flex-[2]" />
        <Field
          label="State"
          autoComplete="address-level1"
          value={address.state}
          onChange={(event) => setAddress((a) => ({ ...a, state: event.target.value.replace(/[^a-zA-Z]/g, '').toUpperCase().slice(0, 2) }))}
          error={problems.state}
          className="flex-1"
          maxLength={2}
          autoCapitalize="characters"
        />
      </div>
      <Field label="ZIP code" autoComplete="postal-code" inputMode="numeric" value={address.zip} onChange={set('zip')} error={problems.zip} className="emp-field-short" />
      <p className="emp-hint">{companyFor(brand, contractor, true)} checks the new address before it's used.</p>
      <StepUpNote />
      {answered
        ? <FormMessage tone="bad">This request was already answered or cancelled, so your edit wasn't sent. Tap Cancel to see your address now. You can ask for another change there.</FormMessage>
        : <ChangeProblem change={change} />}
      <FormButtons saving={change.saving} label={requestId ? 'Save request' : 'Send request'} onCancel={onClose} />
    </form>
  );
}

function RequestStatus({ request }: { request: AddressRequest }): ReactElement {
  if (request.status === 'pending') return <Chip tone="warn">Waiting for approval</Chip>;
  if (request.status === 'approved') return <Chip tone="good">Approved</Chip>;
  if (request.status === 'superseded') return <Chip tone="warn">Replaced</Chip>;
  return <Chip tone="bad">Not approved</Chip>;
}

function AddressCard({ profile, onSaved, editable, notice, onAnswered }: ProfileProps & { onAnswered: () => void }): ReactElement {
  const { api, state } = useReadySession();
  const brand = useBrand();
  // The request being edited is kept as it was: an answer that arrives meanwhile must not take the form away.
  const [form, setForm] = useState<'new' | AddressRequest | null>(null);
  const cancel = useChange();
  const request = profile.addressRequest;
  const pending = request?.status === 'pending' ? request : null;
  const contractor = state.info.workerType === '1099';
  const company = companyFor(brand, contractor);
  const note = !form && (request?.status === 'approved' || request?.status === 'rejected') ? request.decisionNote : null;

  const cancelRequest = async (): Promise<void> => {
    if (!pending) return;
    const saved = await cancel.run('request', () => api.cancelAddressRequest(state.link.id, pending.id));
    if (saved) onSaved(saved, 'Request cancelled.');
  };

  // "What you asked for" links here, to change or cancel a request that's waiting.
  const card = useRef<HTMLElement>(null);
  const { hash, key: visit } = useLocation();
  const showCard = useCallback(() => {
    card.current?.scrollIntoView?.({ block: 'start' });
    card.current?.focus({ preventScroll: true });
  }, []);
  useEffect(() => {
    if (hash === `#${HOME_ADDRESS_ANCHOR}`) showCard();
  }, [hash, visit, showCard]);
  // Sending closes a form taller than what replaces it, which left the person somewhere down the
  // page: bring this card, with what was sent, back in front of them.
  const sent = useRef(false);
  const savedFromForm: ProfileProps['onSaved'] = (next, message) => {
    sent.current = true;
    onSaved(next, message);
  };
  useEffect(() => {
    if (form || !sent.current) return;
    sent.current = false;
    showCard();
  }, [form, showCard]);

  return (
    <Card ref={card} id={HOME_ADDRESS_ANCHOR} tabIndex={-1} title="Home address" className="scroll-mt-4" action={note ? <HideAmountsToggle /> : undefined}>
      <div className="space-y-4">
        <p className="emp-hint">{state.info.workerType === '1099'
          ? 'Used for payments, your 1099-NEC and other tax and work documents.'
          : 'Used for paychecks, W-2s and other tax and work documents.'}</p>
        {!form && <SavedNotice notice={notice} />}
        {form === 'new' && <AddressForm initial={profile.address ? { ...profile.address } : EMPTY_ADDRESS} onSaved={savedFromForm} onClose={() => setForm(null)} />}
        {form && form !== 'new' && <AddressForm initial={form.requested} requestId={form.id} onSaved={savedFromForm} onAnswered={onAnswered} onClose={() => setForm(null)} />}
        {!form && (
          pending ? (
            <div className="space-y-4">
              {/* Said first, so nobody fills in a second request while one waits (round 2, point 9). */}
              <p className="font-semibold text-neutral-900" data-testid="address-already-asked">
                You already asked to change it to {addressLines(pending.requested).join(', ')}.{editable && ' Change that one?'}
              </p>
              <div>
                <p className="emp-label-quiet">Address we have now</p>
                <AddressBlock address={profile.address} />
              </div>
              <div className="flex flex-wrap items-center gap-2">
                <RequestStatus request={pending} />
                <span className="emp-hint">{pending.submittedAt ? `You asked for this on ${longDate(pending.submittedAt)}` : 'You asked for this'}</span>
              </div>
              {!notice && <p className="text-neutral-700">{company} will review it. You'll see the answer here.</p>}
              {editable && (
                <div className="emp-form-buttons">
                  <EmpButton variant="secondary" onClick={() => setForm(pending)}>Edit request</EmpButton>
                  <EmpButton variant="quiet" onClick={() => { void cancelRequest(); }} disabled={cancel.saving}>{cancel.saving ? 'Cancelling…' : 'Cancel request'}</EmpButton>
                </div>
              )}
              <ChangeProblem change={cancel} />
            </div>
          ) : (
            <div className="space-y-4">
              <AddressBlock address={profile.address} />
              {request?.status === 'approved' && (
                <FormMessage tone="good">
                  {request.decidedAt ? `Your new address was approved on ${longDate(request.decidedAt)}.` : 'Your new address was approved.'} {state.info.workerType === '1099'
                    ? 'This is the address on file for your tax documents.'
                    : state.info.w2Delivery === 'mailed' ? 'Your W-2 will be mailed here.' : 'This is the address on file for your W-2.'}
                  {note && <div className="mt-1"><ReviewerNote note={note} /></div>}
                </FormMessage>
              )}
              {request?.status === 'superseded' && (
                <div className="space-y-1">
                  <div className="flex flex-wrap items-center gap-2"><RequestStatus request={request} />{request.decidedAt && <span className="emp-hint">{longDate(request.decidedAt)}</span>}</div>
                  <p className="text-neutral-700">Replaced by a change from {contractor ? 'the company' : 'your employer'}. The address above is the one on file now.</p>
                </div>
              )}
              {request?.status === 'rejected' && (
                <div className="space-y-1">
                  <div className="flex flex-wrap items-center gap-2"><RequestStatus request={request} />{request.decidedAt && <span className="emp-hint">{longDate(request.decidedAt)}</span>}</div>
                  <div className="text-neutral-700">{note ? <ReviewerNote note={note} /> : <p>{`Your request to change it to ${addressLines(request.requested).join(', ')} wasn't approved. ${askManager(brand, 'Questions? Ask your manager', contractor)}`}</p>}</div>
                </div>
              )}
              {editable && (profile.otherRequestPending
                ? <OtherRequestNote request={profile.otherRequest} brand={brand} contractor={contractor} />
                : <EmpButton variant="secondary" className="emp-narrow-button" block onClick={() => setForm('new')}>Request a change</EmpButton>)}
            </div>
          )
        )}
      </div>
    </Card>
  );
}

/**
 * A change already waiting on this record that isn't this sign-in's own
 * address request: who asked (a role, never a name) and the day. What it
 * changes stays private (round 1, M1: "who sent it?").
 */
export function OtherRequestNote({ request, brand, contractor }: { request: EmployeeProfile['otherRequest']; brand: EmployeeBrand; contractor: boolean }): ReactElement {
  const what = request?.address ? 'a change to your address' : 'a change to your details';
  // A contractor has no manager there: the company itself asked.
  const manager = contractor ? companyFor(brand, true, true) : brand.isFallback ? 'A manager' : `A manager at ${brand.name}`;
  const who = request?.from === 'you' ? 'You' : request?.from === 'manager' ? manager : request?.from === 'payroll' ? 'Your payroll office' : null;
  const when = request?.sentOn ? ` on ${longDate(request.sentOn)}` : '';
  return (
    <p className="text-neutral-700" data-testid="other-request-note">
      {who ? `${who} asked for ${what}${when}. It's waiting for review.` : 'A change is already being reviewed.'} You can request a new address after it's decided.
    </p>
  );
}

// ---------- Emergency contacts ----------

function EmergencyForm({ contact, onSaved, onClose }: { contact?: EmergencyContact; onSaved: ProfileProps['onSaved']; onClose: () => void }): ReactElement {
  const { api, state } = useReadySession();
  const [draft, setDraft] = useState({ name: contact?.name ?? '', relationship: contact?.relationship ?? '' });
  const [phoneDraft, setPhoneDraft] = useState<string | null>(null);
  const phone = phoneDraft ?? contact?.phone ?? '';
  const [problems, setProblems] = useState<{ name?: string; phone?: string }>({});
  const [formKey, setFormKey] = useState(0);
  const change = useChange();
  const submit = async (event: { preventDefault: () => void }, another: boolean): Promise<void> => {
    event.preventDefault();
    const next = { name: draft.name.trim() ? undefined : 'Enter their name.', phone: phoneProblem(phone) ?? undefined };
    setProblems(next);
    if (next.name || next.phone) return;
    const saved = await change.run('emergency contact', () => api.saveEmergencyContact(state.link.id, { id: contact?.id, ...draft, phone }));
    if (!saved) return;
    onSaved(saved, another ? `${draft.name.trim()} saved. Add another contact.` : `${draft.name.trim()} saved.`);
    if (another) {
      setDraft({ name: '', relationship: '' });
      setPhoneDraft(null);
      setFormKey((n) => n + 1);
    } else {
      onClose();
    }
  };
  const prefix = contact ? `emp-ec-${contact.id}` : `emp-ec-new-${formKey}`;
  return (
    <form key={formKey} className="emp-form" onSubmit={(event) => { void submit(event, false); }} noValidate aria-label={contact ? `Edit ${contact.name}` : 'New emergency contact'}>
      <Field id={`${prefix}-name`} label="Name" autoComplete="off" value={draft.name} onChange={(e) => setDraft((d) => ({ ...d, name: e.target.value }))} error={problems.name} autoFocus />
      <Field id={`${prefix}-relationship`} label="Relationship (optional)" hint="For example: mother, partner, friend" autoComplete="off" value={draft.relationship} onChange={(e) => setDraft((d) => ({ ...d, relationship: e.target.value }))} />
      <Field id={`${prefix}-phone`} label="Phone" type="tel" inputMode="tel" autoComplete="off" value={phoneDraft ?? formatPhone(contact?.phone)} onChange={(e) => setPhoneDraft(e.target.value)} error={problems.phone} />
      <StepUpNote />
      <ChangeProblem change={change} />
      <FormButtons
        saving={change.saving}
        label="Save"
        onCancel={onClose}
        extra={contact ? undefined : (
          <EmpButton variant="secondary" disabled={change.saving} onClick={(event) => { void submit(event, true); }}>Save &amp; add another</EmpButton>
        )}
      />
    </form>
  );
}

function EmergencyCard({ profile, onSaved, editable, notice }: ProfileProps): ReactElement {
  const { api, state } = useReadySession();
  const [editing, setEditing] = useState<string | 'new' | null>(null);
  // Removing asks once, in the row itself, so a slip of the thumb can't delete someone.
  const [confirming, setConfirming] = useState<string | null>(null);
  const remove = useChange();
  const removeContact = async (contact: EmergencyContact): Promise<void> => {
    const saved = await remove.run('emergency contacts', () => api.removeEmergencyContact(state.link.id, contact.id));
    if (saved) {
      setConfirming(null);
      onSaved(saved, `${contact.name} removed.`);
    }
  };
  return (
    <Card title="Emergency contacts">
      <div className="space-y-4">
        <SavedNotice notice={notice} />
        {profile.emergencyContacts.length === 0 && editing !== 'new' && <p className="text-neutral-600">No emergency contacts yet. Add someone we can call if something happens at work.</p>}
        {profile.emergencyContacts.length > 0 && (
          <ul className="emp-details-list" aria-label="Emergency contacts">
            {profile.emergencyContacts.map((contact) => (
              <li key={contact.id}>
                {editing === contact.id ? <EmergencyForm contact={contact} onSaved={onSaved} onClose={() => setEditing(null)} /> : (
                  <div className="space-y-2">
                    <div className="emp-detail">
                      <div className="min-w-0 flex-1">
                        <p className="emp-detail-value break-words">{contact.name}</p>
                        <p className="emp-row-sub">{[contact.relationship, contact.phone && formatPhone(contact.phone)].filter(Boolean).join(' · ')}</p>
                      </div>
                      {editable && !editing && confirming !== contact.id && (
                        <div className="flex gap-1">
                          <EmpButton variant="quiet" className="emp-icon-button" aria-label={`Edit ${contact.name}`} onClick={() => setEditing(contact.id)}><Pencil aria-hidden="true" className="size-5" /></EmpButton>
                          <EmpButton variant="quiet" className="emp-icon-button" aria-label={`Remove ${contact.name}`} onClick={() => setConfirming(contact.id)} disabled={remove.saving}><Trash2 aria-hidden="true" className="size-5" /></EmpButton>
                        </div>
                      )}
                    </div>
                    {editable && confirming === contact.id && (
                      <div className="emp-confirm" role="group" aria-label={`Remove ${contact.name}?`}>
                        <p className="font-semibold">Remove {contact.name} from your emergency contacts?</p>
                        <div className="emp-form-buttons">
                          <EmpButton variant="danger" onClick={() => { void removeContact(contact); }} disabled={remove.saving} aria-busy={remove.saving}>
                            {remove.saving ? 'Removing…' : 'Remove'}
                          </EmpButton>
                          <EmpButton variant="quiet" onClick={() => setConfirming(null)} disabled={remove.saving}>Keep</EmpButton>
                        </div>
                        <ChangeProblem change={remove} />
                      </div>
                    )}
                  </div>
                )}
              </li>
            ))}
          </ul>
        )}
        {editing === 'new' && <EmergencyForm onSaved={onSaved} onClose={() => setEditing(null)} />}
        {editable && !editing && !confirming && (
          <EmpButton variant="secondary" className="emp-narrow-button" block onClick={() => setEditing('new')}>
            <Plus aria-hidden="true" className="size-5" />Add a contact
          </EmpButton>
        )}
      </div>
    </Card>
  );
}

// ---------- Read-only details ----------

function LegalCard({ profile }: { profile: EmployeeProfile }): ReactElement {
  const firm = usePayrollFirmName();
  const brand = useBrand();
  // A contractor may file under an EIN, and has no manager: plain words for them (round 1, I2).
  if (useIsContractor()) {
    return (
      <Card title="Legal name and tax number">
        <div className="space-y-4">
          <DetailRow label="Legal name" value={profile.legalName} />
          <div className="emp-notice-inline" role="note">
            <p className="font-bold">{askManager(brand, 'To change these, ask your manager', true)}</p>
            <p className="text-neutral-700">{sentenceStart(firm)} runs payroll and keeps your legal name and tax number on your tax records.</p>
          </div>
        </div>
      </Card>
    );
  }
  return (
    <Card title="Name and Social Security number">
      <div className="space-y-4">
        <DetailRow label="Legal name" value={profile.legalName} />
        <div className="emp-notice-inline" role="note">
          <p className="font-bold">To change these, ask your manager to put you in touch with {firm}.</p>
          <p className="text-neutral-700">
            {sentenceStart(firm)} runs payroll and keeps your legal name and Social Security number on your tax records. Have these ready:
          </p>
          <ul className="emp-bullets">
            <li>Your Social Security card showing the new name or number</li>
            <li>For a name change, the paper that changed it, such as a marriage certificate or court order</li>
            <li>A photo ID</li>
          </ul>
        </div>
      </div>
    </Card>
  );
}

function PaymentCard({ profile }: { profile: EmployeeProfile }): ReactElement | null {
  const brand = useBrand();
  const contractor = useIsContractor();
  if (!profile.paymentMethod) return null;
  return (
    <Card title="How you're paid">
      <DetailRow label="Payment method" value={profile.paymentMethod === 'direct_deposit' ? 'Direct deposit' : 'Paper check'} />
      <p className="emp-hint mt-2">{`To change it, ask ${companyFor(brand, contractor)}.`}</p>
    </Card>
  );
}

function AccountCard(): ReactElement {
  const signOut = useSignOut();
  const { state, chooseLink, isViewOnly } = useReadySession();
  const contractor = state.info.workerType === '1099';
  return (
    <div className="emp-form-buttons">
      {state.links.length > 1 && <EmpButton variant="secondary" onClick={() => chooseLink(null)}>Switch employer</EmpButton>}
      {/* A support view is someone else's account: no account settings there. */}
      {!isViewOnly && (
        <EmpButtonLink variant="secondary" to={SECURITY_PATH} state={securityLinkState(contractor)}>
          <ShieldCheck aria-hidden="true" className="size-6" />
          Sign-in &amp; security
        </EmpButtonLink>
      )}
      <EmpButton variant="secondary" className="emp-narrow-button" onClick={() => { void signOut(); }}>
        <LogOut aria-hidden="true" className="size-6" />
        Sign out
      </EmpButton>
    </div>
  );
}

// ---------- Time clock PIN (#877) ----------

/** Why a PIN change didn't save. It never says anything about another worker's PIN. */
function kioskPinChangeMessage(error: unknown): string {
  if (error instanceof StepUpCancelledError) return "Not saved. To change your PIN, confirm it's you.";
  if (error instanceof EmployeeApiError) {
    switch (error.kind) {
      case 'invalid': return "That PIN can't be used. Pick a different one.";
      case 'conflict': return "Your company's time clock gives out PINs automatically. Ask your manager for a new one.";
      case 'rate_limited': return "You've changed your PIN too many times today. Try again tomorrow, or ask your manager.";
      case 'resource_not_found': return 'Your time clock number was turned off. Ask your manager.';
      case 'offline': return "You're offline. Connect to Wi-Fi or data, then try again.";
      case 'network': return "We couldn't reach the server. Check your Wi-Fi or signal, then try again.";
      case 'employee_app_unavailable': return EMPLOYEE_APP_UNAVAILABLE_MESSAGE;
      default: break;
    }
  }
  return "Couldn't change your PIN. Try again in a minute.";
}

function KioskPinForm({ status, onSaved, onClose }: { status: KioskPinStatus; onSaved: (next: KioskPinStatus) => void; onClose: () => void }): ReactElement {
  const words = useIsContractor() ? contractorWording : (text: string) => text;
  const { api, state, reportError } = useReadySession();
  const { stepUp, openAccountSettings } = useEmployeeAuth();
  const [pin, setPin] = useState('');
  const [confirmation, setConfirmation] = useState('');
  const [problems, setProblems] = useState<KioskPinProblems>({});
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);
  const [error, setError] = useState<string | null>(null);
  const [needsTwoStep, setNeedsTwoStep] = useState(false);
  const pinOnly = status.identificationMode === 'pin_only';
  const longest = pinOnly ? status.pinMax : 8;
  const digits = (value: string): string => value.replace(/\D/g, '').slice(0, longest);
  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (savingRef.current) return;
    const next = kioskPinProblems(pin, confirmation, status.workerCode, pinOnly, { min: status.pinLength, max: status.pinMax });
    setProblems(next);
    setError(null);
    setNeedsTwoStep(false);
    if (next.pin || next.confirmation) return;
    savingRef.current = true;
    setSaving(true);
    try {
      const saved = await stepUp(() => changeKioskPin(api, state.link.id, pin, confirmation));
      if (!saved) throw new EmployeeApiError('server');
      onSaved(saved);
    } catch (failure) {
      if (failure instanceof EmployeeApiError && failure.kind === 'mfa_enrollment_required') {
        setNeedsTwoStep(true);
        setError('Not saved. To change your PIN, set up two-step sign-in first.');
      } else if (isSessionError(failure)) {
        reportError(failure);
      } else {
        setError(kioskPinChangeMessage(failure));
      }
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  };
  return (
    <form className="emp-form" onSubmit={(event) => { void submit(event); }} noValidate aria-label="New time clock PIN">
      <Field
        label="New PIN"
        hint={pinOnly ? `Choose ${status.pinLength} to ${status.pinMax} digits. ${WEAK_PIN_HINT}` : '4 to 8 digits.'}
        type="password"
        inputMode="numeric"
        autoComplete="new-password"
        maxLength={longest}
        value={pin}
        onChange={(event) => setPin(digits(event.target.value))}
        error={problems.pin}
        className="emp-field-short"
        autoFocus
      />
      <Field
        label="Type the new PIN again"
        type="password"
        inputMode="numeric"
        autoComplete="new-password"
        maxLength={longest}
        value={confirmation}
        onChange={(event) => setConfirmation(digits(event.target.value))}
        error={problems.confirmation}
        className="emp-field-short"
      />
      <StepUpNote />
      {error && (
        <FormMessage tone="bad">
          <p>{words(error)}</p>
          {needsTwoStep && <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={openAccountSettings}>Set up two-step sign-in</EmpButton>}
        </FormMessage>
      )}
      <FormButtons saving={saving} label="Save new PIN" onCancel={onClose} />
    </form>
  );
}

/**
 * The worker's own time clock number and PIN. Shown only while the phone
 * clock is on and the worker can make changes; hidden for a worker staff
 * haven't given a time clock number.
 */
export function KioskPinCard(): ReactElement | null {
  const { api, readOnly, state: session, reportError } = useReadySession();
  const { stepUp, openAccountSettings } = useEmployeeAuth();
  const brand = useBrand();
  const contractor = session.info.workerType === '1099';
  const enabled = session.info.features.phoneClock === true && !readOnly;
  const { state, reload, update } = useEmployeeData<KioskPinStatus | null>(enabled ? 'kiosk-pin' : null, loadKioskPin, { refreshOnEntry: true });
  const [editing, setEditing] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const [generatedPin, setGeneratedPin] = useState<string | null>(null);
  const [generating, setGenerating] = useState(false);
  const [generateError, setGenerateError] = useState<string | null>(null);
  const [generateNeedsTwoStep, setGenerateNeedsTwoStep] = useState(false);
  if (!enabled || state.status === 'loading') return null;
  if (state.status === 'error') return <Card title="Time clock PIN"><LoadProblem kind={state.kind} onRetry={reload} what="your time clock PIN" /></Card>;
  const status = state.data;
  if (!status) return null;
  const manager = askManager(brand, 'ask your manager', contractor);
  const pinOnly = status.identificationMode === 'pin_only';
  const canChoose = status.canChange || (pinOnly && status.pinSelfSetPending);
  const getNewPin = async (): Promise<void> => {
    if (generating) return;
    setGenerating(true);
    setGenerateError(null);
    setGenerateNeedsTwoStep(false);
    try {
      const result = await stepUp(() => generateKioskPin(api, session.link.id));
      setGeneratedPin(result.pin);
      setEditing(false);
      if (result.status) update(result.status);
    } catch (failure) {
      if (failure instanceof EmployeeApiError && failure.kind === 'mfa_enrollment_required') {
        setGenerateNeedsTwoStep(true);
        setGenerateError('Not saved. To get a new PIN, set up two-step sign-in first.');
      } else if (isSessionError(failure)) {
        reportError(failure);
      } else {
        setGenerateError(kioskPinChangeMessage(failure));
      }
    } finally {
      setGenerating(false);
    }
  };
  return (
    <Card title="Time clock PIN">
      <div className="space-y-4">
        {!editing && <SavedNotice notice={notice} />}
        {status.pinSelfSetPending && <FormMessage tone="info"><strong>Set your {pinOnly ? `${status.pinLength}–${status.pinMax} digit` : '4–8 digit'} time clock PIN to start clocking in.</strong></FormMessage>}
        {generatedPin && (
          <div className="rounded-xl border-2 border-emerald-700 bg-emerald-50 p-4" role="status" aria-live="polite">
            <p className="font-semibold text-emerald-950">Your new time clock PIN</p>
            <p className="my-4 font-mono text-3xl font-bold tracking-[0.2em] text-neutral-950">{generatedPin}</p>
            <p className="mb-4 text-sm text-emerald-950">Save this PIN now. It will only be shown once.</p>
            <div className="flex flex-wrap gap-2">
              <EmpButton variant="secondary" onClick={() => { void navigator.clipboard?.writeText(generatedPin); }}>Copy PIN</EmpButton>
              <EmpButton onClick={() => setGeneratedPin(null)}>Done — I saved it</EmpButton>
            </div>
          </div>
        )}
        {generateError && (
          <FormMessage tone="bad">
            <p>{contractor ? contractorWording(generateError) : generateError}</p>
            {generateNeedsTwoStep && <EmpButton variant="secondary" className="emp-btn-small mt-2" onClick={openAccountSettings}>Set up two-step sign-in</EmpButton>}
          </FormMessage>
        )}
        {status.lockedUntil && !editing && (
          <FormMessage tone="bad">
            <p>
              Your number is locked until {guamTime(status.lockedUntil)} after too many wrong PINs.
              {canChoose ? ' Changing your PIN unlocks it now.' : ` To get in sooner, ${manager}`}
            </p>
          </FormMessage>
        )}
        <div className="emp-details-list">
          {!pinOnly && <DetailRow label="Worker number" value={status.workerCode} />}
          {editing ? <KioskPinForm
            status={status}
            onClose={() => setEditing(false)}
            onSaved={(next) => {
              update(next);
              setGeneratedPin(null);
              setGenerateError(null);
              setEditing(false);
              setNotice('PIN changed. Use your new PIN at the time clock.');
            }}
          /> : (
            <DetailRow
              label="PIN"
              value={status.pinSelfSetPending
                ? 'Not set yet — choose your own PIN or get a new one'
                : status.setBy === 'you'
                  ? `Set by you on ${guamDate(status.configuredAt)}`
                  : `Set by ${contractor ? 'the company' : 'your manager'} on ${guamDate(status.configuredAt)}`}
              badge={canChoose && !status.pinSelfSetPending && status.setBy === 'staff' ? <Chip tone="warn" icon={KeyRound}>Change it to one only you know</Chip> : undefined}
              action={canChoose ? <ChangeButton label={pinOnly ? 'Choose my own PIN' : 'Change time clock PIN'} onClick={() => { setNotice(null); setEditing(true); }} /> : undefined}
            />
          )}
        </div>
        <p className="emp-hint">
          {canChoose
            ? (pinOnly ? `Type your PIN at the time clock, then press Continue if the time clock asks. Keep it private. You can change it here, or ${manager}` : `Use this number and PIN at the time clock. Keep your PIN private. Forgot it? Change it here, or ${manager}`)
            : `Your company's time clock gives out PINs automatically, so you can't choose your own. Keep yours private. Forgot it? ${askManager(brand, 'Ask your manager', contractor)}`}
        </p>
        {/* One way in: someone who can choose a PIN opens Change, and finds "Get a new PIN" there too. */}
        {(editing || !canChoose || status.pinSelfSetPending) && status.canGenerate && !generatedPin && (
          <EmpButton variant="secondary" disabled={generating} onClick={() => { void getNewPin(); }}>
            {generating ? 'Getting a new PIN…' : 'Get a new PIN'}
          </EmpButton>
        )}
      </div>
    </Card>
  );
}

function ProfileCards({ loaded: { state, reload, update, recheck } }: { loaded: ProfileData }): ReactElement {
  const { readOnly, isFormer, isViewOnly, state: session } = useReadySession();
  const brand = useBrand();
  const [saved, setSaved] = useState<{ card: 'contact' | 'address' | 'emergency'; message: string } | null>(null);
  if (state.status === 'loading') return <Card><SkeletonRows rows={4} label="Loading your details" /></Card>;
  if (state.status === 'error') return <Card><LoadProblem kind={state.kind} onRetry={reload} what="your details" /></Card>;
  const editable = !readOnly;
  const props = (card: 'contact' | 'address' | 'emergency'): ProfileProps => ({
    profile: state.data,
    editable,
    notice: saved?.card === card ? saved.message : null,
    onSaved: (profile, message) => {
      update(profile);
      setSaved({ card, message });
    },
  });
  return (
    <>
      {/* A view-only look at a former employee shows what they'd see; the banner already says it's view only. */}
      {isFormer && (
        <div className="emp-notice-inline emp-span-all" role="note">
          <p className="text-neutral-700">Your details can't be changed here after your job ends. If you move, tell {companyFor(brand, session.info.workerType === '1099')} so your {session.info.workerType === '1099' ? '1099-NEC' : 'W-2'} reaches you.</p>
        </div>
      )}
      {isViewOnly && !isFormer && (
        <div className="emp-notice-inline emp-span-all" role="note"><p className="text-neutral-700">View only. Changes are turned off.</p></div>
      )}
      <ContactCard {...props('contact')} />
      <AddressCard {...props('address')} onAnswered={recheck} />
      <EmergencyCard {...props('emergency')} />
      <LegalCard profile={state.data} />
      {/* My job says how they're paid while the job is current. */}
      {isFormer && <PaymentCard profile={state.data} />}
    </>
  );
}

/** With contact updates off, who to tell about a new address, phone or email. */
export function ContactUpdatesOff(): ReactElement {
  const who = useWhoToTell();
  return <p>Your address, phone and email can't be changed in this app. If any of them change, tell {who}. <Link to="/help" className="emp-link-inline" onClick={focusHeadingOnNextScreen}>See Help</Link></p>;
}

export function MyInfoTab(): ReactElement {
  const { state } = useReadySession();
  const { features } = state.info;
  // Loaded once here and shared: the server logs each read, and a change saved in one card shows in the others.
  const profile = useProfile({ enabled: features.profileRequests });
  const consents = useDeliveryConsents({ enabled: features.deliveryConsent });
  return (
    <Page title="My info">
      <div className="emp-cards-grid">
        <AskedForCard profile={profile.state} />
        {/* A new worker can't clock in at the tablet until their PIN is set, so it stays near the top. */}
        <KioskPinCard />
        {features.profileRequests ? <ProfileCards loaded={profile} /> : (
          <Card>
            <Placeholder icon={UserRound} title="Your contact details">
              <ContactUpdatesOff />
            </Placeholder>
          </Card>
        )}
        <MyJobCard />
        {/* People looked here for paperless; the terms are in the cards below. */}
        <PayStubDeliveryChoice card loaded={consents} />
        {features.deliveryConsent && (
          // The server lists W-2GU for a 1099 contractor only when a consent from
          // their months as an employee remains (StatusPresenter.kinds_for).
          <DeliveryConsentSection kinds={['pay_statements', 'w2gu']} loaded={consents} />
        )}
      </div>
      <AccountCard />
    </Page>
  );
}
