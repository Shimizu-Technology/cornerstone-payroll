import { useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Pencil, Plus, Star, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { validationMessage } from '@/lib/tax-practice';
import {
  taxPracticeApi, type TaxClientContact, type TaxClientContactInput, type TaxDependent, type TaxDependentInput,
} from '@/services/tax-practice';
import { CheckboxRow, ConfirmDialog, TaxDialog } from './TaxFormParts';

/** One save at a time per form, so a second tap never sends the change twice (UI-07). */
function useSingleFlight(): [boolean, (task: () => Promise<void>) => Promise<void>] {
  const [busy, setBusy] = useState(false);
  const running = useRef(false);
  const run = async (task: () => Promise<void>) => {
    if (running.current) return;
    running.current = true;
    setBusy(true);
    try {
      await task();
    } finally {
      running.current = false;
      setBusy(false);
    }
  };
  return [busy, run];
}

function EmptyRow({ children }: { children: string }): ReactElement {
  return <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">{children}</p>;
}

const iconButton = 'inline-flex h-11 w-11 items-center justify-center rounded-full text-neutral-600 hover:bg-neutral-100 hover:text-neutral-950 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

interface ContactsProps {
  clientId: number;
  contacts: TaxClientContact[];
  onChange: (contacts: TaxClientContact[]) => void;
}

const EMPTY_CONTACT: TaxClientContactInput = { first_name: '', last_name: '', email: '', phone: '', role: '', is_primary: false };

export function TaxClientContacts({ clientId, contacts, onChange }: ContactsProps): ReactElement {
  const [editing, setEditing] = useState<TaxClientContact | 'new' | null>(null);
  const [removing, setRemoving] = useState<TaxClientContact | null>(null);
  const [form, setForm] = useState<TaxClientContactInput>(EMPTY_CONTACT);
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  function open(contact: TaxClientContact | 'new'): void {
    setFailure(undefined);
    setForm(contact === 'new'
      ? { ...EMPTY_CONTACT, is_primary: contacts.length === 0 }
      : { first_name: contact.first_name, last_name: contact.last_name, email: contact.email ?? '', phone: contact.phone ?? '', role: contact.role ?? '', is_primary: contact.is_primary });
    setEditing(contact);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!form.first_name.trim() || !form.last_name.trim()) {
      setFailure('Enter the contact’s first and last name.');
      return;
    }
    const input: TaxClientContactInput = {
      first_name: form.first_name.trim(), last_name: form.last_name.trim(), email: form.email?.trim() || null,
      phone: form.phone?.trim() || null, role: form.role?.trim() || null, is_primary: Boolean(form.is_primary),
    };
    void run(async () => {
      try {
        const saved = editing === 'new' || !editing
          ? await taxPracticeApi.createContact(clientId, input)
          : await taxPracticeApi.updateContact(clientId, editing.id, input);
        const others = contacts.filter((contact) => contact.id !== saved.id)
          .map((contact) => (saved.is_primary ? { ...contact, is_primary: false } : contact));
        onChange([...others, saved].sort((a, b) => Number(b.is_primary) - Number(a.is_primary)));
        setEditing(null);
      } catch (error) {
        setFailure(`${validationMessage(error, 'The contact couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  function remove(): void {
    if (!removing) return;
    void run(async () => {
      try {
        await taxPracticeApi.deleteContact(clientId, removing.id);
        onChange(contacts.filter((contact) => contact.id !== removing.id));
        setRemoving(null);
      } catch (error) {
        setFailure(validationMessage(error, 'The contact couldn’t be removed. Try again.'));
      }
    });
  }

  return (
    <section aria-labelledby="tax-contacts-title" className="space-y-3">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h2 id="tax-contacts-title" className="text-base font-bold text-neutral-950">Contacts</h2>
          <p className="text-sm text-neutral-600">People you talk to about this client. The primary contact gets return updates.</p>
        </div>
        <Button type="button" variant="outline" onClick={() => open('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add contact</Button>
      </div>
      {contacts.length === 0 ? <EmptyRow>No contacts yet.</EmptyRow> : (
        <ul className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {contacts.map((contact) => (
            <li key={contact.id} className="flex items-start justify-between gap-3 px-4 py-3">
              <div className="min-w-0">
                <p className="flex flex-wrap items-center gap-2 font-semibold text-neutral-950">
                  <span className="break-words">{contact.first_name} {contact.last_name}</span>
                  {contact.is_primary && <Badge variant="info"><Star aria-hidden="true" className="mr-1 h-3 w-3" />Primary</Badge>}
                </p>
                <p className="mt-0.5 break-words text-sm text-neutral-600">
                  {[contact.role, contact.email, contact.phone].filter(Boolean).join(' · ') || 'No email or phone yet'}
                </p>
              </div>
              <div className="flex shrink-0">
                <button type="button" className={iconButton} aria-label={`Edit ${contact.first_name} ${contact.last_name}`} onClick={() => open(contact)}>
                  <Pencil aria-hidden="true" className="h-4 w-4" />
                </button>
                <button type="button" className={iconButton} aria-label={`Remove ${contact.first_name} ${contact.last_name}`} onClick={() => { setFailure(undefined); setRemoving(contact); }}>
                  <Trash2 aria-hidden="true" className="h-4 w-4" />
                </button>
              </div>
            </li>
          ))}
        </ul>
      )}

      <TaxDialog
        open={editing !== null}
        onOpenChange={(next) => { if (!next) setEditing(null); }}
        busy={busy}
        title={editing === 'new' ? 'Add a contact' : 'Edit contact'}
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setEditing(null)} disabled={busy}>Cancel</Button>
          <Button type="submit" form="tax-contact-form" loading={busy}>Save contact</Button>
        </>}
      >
        <form id="tax-contact-form" noValidate className="space-y-4" onSubmit={submit}>
          {failure && <Alert tone="error">{failure}</Alert>}
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="First name" autoComplete="off" value={form.first_name} onChange={(event) => setForm({ ...form, first_name: event.target.value })} />
            <Input label="Last name" autoComplete="off" value={form.last_name} onChange={(event) => setForm({ ...form, last_name: event.target.value })} />
            <Input label="Email (optional)" type="email" autoComplete="off" value={form.email ?? ''} onChange={(event) => setForm({ ...form, email: event.target.value })} />
            <Input label="Phone (optional)" type="tel" autoComplete="off" value={form.phone ?? ''} onChange={(event) => setForm({ ...form, phone: event.target.value })} />
          </div>
          <Input label="Relationship (optional)" placeholder="For example spouse or bookkeeper" value={form.role ?? ''} onChange={(event) => setForm({ ...form, role: event.target.value })} />
          <CheckboxRow label="Primary contact" hint="Replaces the current primary contact." checked={Boolean(form.is_primary)} onChange={(value) => setForm({ ...form, is_primary: value })} />
        </form>
      </TaxDialog>

      <ConfirmDialog
        open={removing !== null}
        title="Remove this contact?"
        description={removing ? `${removing.first_name} ${removing.last_name} is removed from this client. The client and its returns aren’t changed.` : ''}
        confirmLabel="Remove contact"
        danger
        busy={busy}
        error={removing ? failure : undefined}
        onCancel={() => setRemoving(null)}
        onConfirm={remove}
      />
    </section>
  );
}

interface DependentsProps {
  clientId: number;
  dependents: TaxDependent[];
  onChange: (dependents: TaxDependent[]) => void;
}

interface DependentForm {
  name: string;
  relationship: string;
  date_of_birth: string;
  months: string;
  is_student: boolean;
  is_disabled: boolean;
  can_be_claimed_by_other: boolean;
}

const EMPTY_DEPENDENT: DependentForm = {
  name: '', relationship: '', date_of_birth: '', months: '12', is_student: false, is_disabled: false, can_be_claimed_by_other: false,
};

export function TaxClientDependents({ clientId, dependents, onChange }: DependentsProps): ReactElement {
  const [editing, setEditing] = useState<TaxDependent | 'new' | null>(null);
  const [removing, setRemoving] = useState<TaxDependent | null>(null);
  const [form, setForm] = useState<DependentForm>(EMPTY_DEPENDENT);
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  function open(dependent: TaxDependent | 'new'): void {
    setFailure(undefined);
    setForm(dependent === 'new' ? EMPTY_DEPENDENT : {
      name: dependent.name, relationship: dependent.relationship ?? '', date_of_birth: '',
      months: dependent.months_lived_with_client === null ? '' : String(dependent.months_lived_with_client),
      is_student: dependent.is_student, is_disabled: dependent.is_disabled, can_be_claimed_by_other: dependent.can_be_claimed_by_other,
    });
    setEditing(dependent);
  }

  function submit(event: FormEvent): void {
    event.preventDefault();
    const months = form.months === '' ? null : Number(form.months);
    if (!form.name.trim()) return setFailure('Enter the dependent’s name.');
    if (months !== null && (!Number.isInteger(months) || months < 0 || months > 12)) return setFailure('Months lived with the client must be 0 to 12.');
    const input: TaxDependentInput = {
      name: form.name.trim(), relationship: form.relationship.trim() || null, months_lived_with_client: months,
      is_student: form.is_student, is_disabled: form.is_disabled, can_be_claimed_by_other: form.can_be_claimed_by_other,
      // A blank date keeps the one on file; it's never prefilled.
      ...(form.date_of_birth ? { date_of_birth: form.date_of_birth } : {}),
    };
    void run(async () => {
      try {
        const saved = editing === 'new' || !editing
          ? await taxPracticeApi.createDependent(clientId, input)
          : await taxPracticeApi.updateDependent(clientId, editing.id, input);
        onChange([...dependents.filter((dependent) => dependent.id !== saved.id), saved]);
        setEditing(null);
      } catch (error) {
        setFailure(`${validationMessage(error, 'The dependent couldn’t be saved.')} Nothing was saved.`);
      }
    });
  }

  function remove(): void {
    if (!removing) return;
    void run(async () => {
      try {
        await taxPracticeApi.deleteDependent(clientId, removing.id);
        onChange(dependents.filter((dependent) => dependent.id !== removing.id));
        setRemoving(null);
      } catch (error) {
        setFailure(validationMessage(error, 'The dependent couldn’t be removed. Try again.'));
      }
    });
  }

  const flags = (dependent: TaxDependent) => [
    dependent.is_student && 'Student', dependent.is_disabled && 'Disabled', dependent.can_be_claimed_by_other && 'Can be claimed by someone else',
  ].filter(Boolean).join(' · ');

  return (
    <section aria-labelledby="tax-dependents-title" className="space-y-3">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h2 id="tax-dependents-title" className="text-base font-bold text-neutral-950">Dependents</h2>
          <p className="text-sm text-neutral-600">Dates of birth stay hidden. Use “Show” under Private details to see them.</p>
        </div>
        <Button type="button" variant="outline" onClick={() => open('new')}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add dependent</Button>
      </div>
      {dependents.length === 0 ? <EmptyRow>No dependents on file.</EmptyRow> : (
        <ul className="divide-y divide-neutral-200 rounded-2xl border border-neutral-200 bg-white">
          {dependents.map((dependent) => (
            <li key={dependent.id} className="flex items-start justify-between gap-3 px-4 py-3">
              <div className="min-w-0">
                <p className="break-words font-semibold text-neutral-950">{dependent.name}</p>
                <p className="mt-0.5 break-words text-sm text-neutral-600">
                  {[dependent.relationship, dependent.has_date_of_birth ? 'Date of birth on file' : 'No date of birth',
                    dependent.months_lived_with_client !== null ? `${dependent.months_lived_with_client} months at home` : null, flags(dependent) || null]
                    .filter(Boolean).join(' · ')}
                </p>
              </div>
              <div className="flex shrink-0">
                <button type="button" className={iconButton} aria-label={`Edit ${dependent.name}`} onClick={() => open(dependent)}>
                  <Pencil aria-hidden="true" className="h-4 w-4" />
                </button>
                <button type="button" className={iconButton} aria-label={`Remove ${dependent.name}`} onClick={() => { setFailure(undefined); setRemoving(dependent); }}>
                  <Trash2 aria-hidden="true" className="h-4 w-4" />
                </button>
              </div>
            </li>
          ))}
        </ul>
      )}

      <TaxDialog
        open={editing !== null}
        onOpenChange={(next) => { if (!next) setEditing(null); }}
        busy={busy}
        title={editing === 'new' ? 'Add a dependent' : 'Edit dependent'}
        footer={<>
          <Button type="button" variant="ghost" onClick={() => setEditing(null)} disabled={busy}>Cancel</Button>
          <Button type="submit" form="tax-dependent-form" loading={busy}>Save dependent</Button>
        </>}
      >
        <form id="tax-dependent-form" noValidate className="space-y-4" onSubmit={submit}>
          {failure && <Alert tone="error">{failure}</Alert>}
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Name" autoComplete="off" value={form.name} onChange={(event) => setForm({ ...form, name: event.target.value })} />
            <Input label="Relationship (optional)" placeholder="For example son or daughter" value={form.relationship} onChange={(event) => setForm({ ...form, relationship: event.target.value })} />
            <Input
              label={editing !== 'new' && editing?.has_date_of_birth ? 'New date of birth (optional)' : 'Date of birth (optional)'}
              helperText={editing !== 'new' && editing?.has_date_of_birth ? 'Leave blank to keep the date on file.' : undefined}
              type="date" value={form.date_of_birth} onChange={(event) => setForm({ ...form, date_of_birth: event.target.value })}
            />
            <Input label="Months lived with the client" inputMode="numeric" maxLength={2} value={form.months} onChange={(event) => setForm({ ...form, months: event.target.value.replace(/\D/g, '') })} />
          </div>
          <div>
            <CheckboxRow label="Full-time student" checked={form.is_student} onChange={(value) => setForm({ ...form, is_student: value })} />
            <CheckboxRow label="Permanently disabled" checked={form.is_disabled} onChange={(value) => setForm({ ...form, is_disabled: value })} />
            <CheckboxRow label="Someone else can claim them" checked={form.can_be_claimed_by_other} onChange={(value) => setForm({ ...form, can_be_claimed_by_other: value })} />
          </div>
        </form>
      </TaxDialog>

      <ConfirmDialog
        open={removing !== null}
        title="Remove this dependent?"
        description={removing ? `${removing.name} is removed from this client’s record.` : ''}
        confirmLabel="Remove dependent"
        danger
        busy={busy}
        error={removing ? failure : undefined}
        onCancel={() => setRemoving(null)}
        onConfirm={remove}
      />
    </section>
  );
}
