import { useLayoutEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { CLIENT_TYPE_LABELS, FILING_STATUS_LABELS, newClientDraftKey, SSN_NOT_KEPT, validationMessage } from '@/lib/tax-practice';
import { useTaxPractice } from './TaxPracticeContext';
import { taxPracticeApi, type TaxClientDetail, type TaxClientInput, type TaxClientType, type TaxFilingStatus } from '@/services/tax-practice';
import { CheckboxRow, FieldGroup, Segmented, TaxDialog } from './TaxFormParts';


interface ClientDraft {
  client_type: TaxClientType;
  first_name: string;
  last_name: string;
  business_name: string;
  email: string;
  phone: string;
  mailing_address: string;
  filing_status: TaxFilingStatus | '';
  spouse_name: string;
  notification_preference: 'email' | 'none';
  is_new_client: boolean;
  has_prior_year_return: boolean;
  has_crypto_transactions: boolean;
  denied_eic_actc: boolean;
  denied_eic_actc_year: string;
  comments: string;
}

const EMPTY_DRAFT: ClientDraft = {
  client_type: 'individual', first_name: '', last_name: '', business_name: '', email: '', phone: '', mailing_address: '',
  filing_status: '', spouse_name: '', notification_preference: 'email', is_new_client: true, has_prior_year_return: false,
  has_crypto_transactions: false, denied_eic_actc: false, denied_eic_actc_year: '', comments: '',
};

function draftFromClient(client: TaxClientDetail): ClientDraft {
  return {
    client_type: client.client_type,
    first_name: client.first_name ?? '',
    last_name: client.last_name ?? '',
    business_name: client.business_name ?? '',
    email: client.email ?? '',
    phone: client.phone ?? '',
    mailing_address: client.mailing_address ?? '',
    filing_status: client.filing_status ?? '',
    spouse_name: client.spouse_name ?? '',
    notification_preference: client.notification_preference,
    is_new_client: client.is_new_client,
    has_prior_year_return: client.has_prior_year_return,
    has_crypto_transactions: client.has_crypto_transactions,
    denied_eic_actc: client.denied_eic_actc,
    denied_eic_actc_year: client.denied_eic_actc_year ? String(client.denied_eic_actc_year) : '',
    comments: client.comments ?? '',
  };
}

/** The new-client draft survives a reload or a trip back. It never holds a date of birth or bank number. */
function readStoredDraft(key: string): ClientDraft | null {
  try {
    const raw = globalThis.sessionStorage?.getItem(key);
    if (!raw) return null;
    const parsed: unknown = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? { ...EMPTY_DRAFT, ...(parsed as Partial<ClientDraft>) } : null;
  } catch {
    return null;
  }
}

function writeStoredDraft(key: string, draft: ClientDraft | null): void {
  try {
    if (draft) globalThis.sessionStorage?.setItem(key, JSON.stringify(draft));
    else globalThis.sessionStorage?.removeItem(key);
  } catch {
    // Storage can be unavailable (private mode); the form still works.
  }
}

const text = (value: string) => value.trim() || null;

function payloadFrom(draft: ClientDraft, creating: boolean): TaxClientInput {
  // Only the fields this client type shows, so an edit never clears the others.
  const names: TaxClientInput = draft.client_type === 'individual'
    ? {
      first_name: text(draft.first_name), last_name: text(draft.last_name), spouse_name: text(draft.spouse_name),
      filing_status: draft.filing_status || null,
    }
    : { business_name: text(draft.business_name) };
  return {
    ...(creating ? { client_type: draft.client_type } : {}),
    ...names,
    email: text(draft.email),
    phone: text(draft.phone),
    mailing_address: text(draft.mailing_address),
    notification_preference: draft.notification_preference,
    is_new_client: draft.is_new_client,
    has_prior_year_return: draft.has_prior_year_return,
    has_crypto_transactions: draft.has_crypto_transactions,
    denied_eic_actc: draft.denied_eic_actc,
    denied_eic_actc_year: draft.denied_eic_actc && draft.denied_eic_actc_year ? Number(draft.denied_eic_actc_year) : null,
    comments: text(draft.comments),
  };
}

type FieldErrors = Partial<Record<'first_name' | 'last_name' | 'business_name' | 'email' | 'denied_eic_actc_year', string>>;

function checkDraft(draft: ClientDraft): FieldErrors {
  const errors: FieldErrors = {};
  if (draft.client_type === 'individual') {
    if (!draft.first_name.trim()) errors.first_name = 'Enter a first name.';
    if (!draft.last_name.trim()) errors.last_name = 'Enter a last name.';
  } else if (!draft.business_name.trim()) {
    errors.business_name = 'Enter the business name.';
  }
  if (draft.email.trim() && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(draft.email.trim())) errors.email = 'Enter an email like name@example.com.';
  if (draft.denied_eic_actc && draft.denied_eic_actc_year && !/^(19|20|21)\d{2}$/.test(draft.denied_eic_actc_year)) {
    errors.denied_eic_actc_year = 'Enter a four-digit year.';
  }
  return errors;
}

interface TaxClientFormDialogProps {
  open: boolean;
  /** Edit this client; without one the dialog adds a new client. */
  client?: TaxClientDetail | null;
  onClose: () => void;
  onSaved: (client: TaxClientDetail) => void;
}

export function TaxClientFormDialog({ open, client, onClose, onSaved }: TaxClientFormDialogProps): ReactElement {
  const creating = !client;
  const draftKey = newClientDraftKey(useTaxPractice());
  const [draft, setDraft] = useState<ClientDraft>(EMPTY_DRAFT);
  const [restored, setRestored] = useState(false);
  const [errors, setErrors] = useState<FieldErrors>({});
  const [failure, setFailure] = useState<string>();
  const [saving, setSaving] = useState(false);
  const savingRef = useRef(false);

  // Before the form is shown, so nothing typed the moment it appears is overwritten.
  useLayoutEffect(() => {
    if (!open) return;
    setErrors({});
    setFailure(undefined);
    if (client) {
      setDraft(draftFromClient(client));
      setRestored(false);
      return;
    }
    const stored = readStoredDraft(draftKey);
    setDraft(stored ?? EMPTY_DRAFT);
    setRestored(Boolean(stored));
  }, [open, client, draftKey]);

  const update = <K extends keyof ClientDraft>(key: K, value: ClientDraft[K]) => {
    setDraft((current) => {
      const next = { ...current, [key]: value };
      if (creating) writeStoredDraft(draftKey, next);
      return next;
    });
    if (key in errors) setErrors((current) => ({ ...current, [key]: undefined }));
  };

  const discard = () => {
    writeStoredDraft(draftKey, null);
    setDraft(EMPTY_DRAFT);
    setRestored(false);
    setErrors({});
  };

  async function submit(event: FormEvent): Promise<void> {
    event.preventDefault();
    // A second tap while the first save runs does nothing (UI-07).
    if (savingRef.current) return;
    const found = checkDraft(draft);
    setErrors(found);
    if (Object.keys(found).length > 0) {
      setFailure('Fix the highlighted fields, then save again.');
      return;
    }
    savingRef.current = true;
    setSaving(true);
    setFailure(undefined);
    try {
      const saved = client
        ? await taxPracticeApi.updateClient(client.id, payloadFrom(draft, false))
        : await taxPracticeApi.createClient(payloadFrom(draft, true));
      if (creating) writeStoredDraft(draftKey, null);
      onSaved(saved);
    } catch (error) {
      setFailure(`${validationMessage(error, 'The client couldn’t be saved.')} Nothing was saved.`);
    } finally {
      savingRef.current = false;
      setSaving(false);
    }
  }

  const individual = draft.client_type === 'individual';
  const formId = creating ? 'tax-client-new-form' : 'tax-client-edit-form';

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={saving}
      wide
      title={creating ? 'Add a tax client' : `Edit ${client.display_name}`}
      description={creating
        ? (individual
          ? 'Only the name is needed now. The rest can wait. Add the birth date on the client’s page after you save, under Private details.'
          : 'Only the business name is needed now. The rest can wait.')
        : 'Changes save for everyone on your Tax team. Birth dates and refund bank details are under Private details on the client’s page.'}
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={saving}>Cancel</Button>
        {creating && restored && <Button type="button" variant="outline" onClick={discard} disabled={saving}>Discard draft</Button>}
        <Button type="submit" form={formId} loading={saving}>{creating ? 'Add client' : 'Save changes'}</Button>
      </>}
    >
      <form id={formId} noValidate onSubmit={(event) => { void submit(event); }} className="space-y-6">
        {restored && <Alert tone="info">We kept the client you were adding. Pick up where you left off, or discard the draft.</Alert>}
        {failure && <Alert tone="error">{failure}</Alert>}
        {creating && (
          <Segmented<TaxClientType>
            label="Client type"
            value={draft.client_type}
            options={(['individual', 'business'] as const).map((value) => ({ value, label: CLIENT_TYPE_LABELS[value] }))}
            onChange={(value) => update('client_type', value)}
          />
        )}
        <FieldGroup title={individual ? 'Taxpayer' : 'Business'}>
          {creating && individual && <p className="text-sm text-neutral-600">{SSN_NOT_KEPT}</p>}
          {individual ? (
            <div className="grid gap-3 sm:grid-cols-2">
              <Input label="First name" autoComplete="off" value={draft.first_name} error={errors.first_name} onChange={(event) => update('first_name', event.target.value)} />
              <Input label="Last name" autoComplete="off" value={draft.last_name} error={errors.last_name} onChange={(event) => update('last_name', event.target.value)} />
              <Select label="Filing status (optional)" value={draft.filing_status} onChange={(event) => update('filing_status', event.target.value as TaxFilingStatus | '')}>
                <option value="">Not decided yet</option>
                {Object.entries(FILING_STATUS_LABELS).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
              </Select>
              <Input label="Spouse’s name (optional)" autoComplete="off" value={draft.spouse_name} onChange={(event) => update('spouse_name', event.target.value)} />
            </div>
          ) : (
            <Input label="Business name" autoComplete="off" value={draft.business_name} error={errors.business_name} onChange={(event) => update('business_name', event.target.value)} />
          )}
        </FieldGroup>
        <FieldGroup title="How to reach them">
          <div className="grid gap-3 sm:grid-cols-2">
            <Input label="Email (optional)" type="email" autoComplete="off" value={draft.email} error={errors.email} onChange={(event) => update('email', event.target.value)} />
            <Input label="Phone (optional)" type="tel" autoComplete="off" value={draft.phone} onChange={(event) => update('phone', event.target.value)} />
          </div>
          <div className="space-y-1.5">
            <label htmlFor={`${formId}-address`} className={FIELD_LABEL}>Mailing address (optional)</label>
            <Textarea id={`${formId}-address`} rows={2} value={draft.mailing_address} onChange={(event) => update('mailing_address', event.target.value)} />
          </div>
          <Segmented<'email' | 'none'>
            label="Status emails about their returns"
            value={draft.notification_preference}
            options={[{ value: 'email', label: 'Email them' }, { value: 'none', label: 'Don’t email this client' }]}
            onChange={(value) => update('notification_preference', value)}
          />
        </FieldGroup>
        <FieldGroup title="This year’s return">
          <div className="grid gap-x-4 sm:grid-cols-2">
            <CheckboxRow label="New client this year" checked={draft.is_new_client} onChange={(value) => update('is_new_client', value)} />
            <CheckboxRow label="We have last year’s return" checked={draft.has_prior_year_return} onChange={(value) => update('has_prior_year_return', value)} />
            <CheckboxRow label="Has crypto transactions" checked={draft.has_crypto_transactions} onChange={(value) => update('has_crypto_transactions', value)} />
            <CheckboxRow label="Earned income or child credit refused before" checked={draft.denied_eic_actc} onChange={(value) => update('denied_eic_actc', value)} />
          </div>
          {draft.denied_eic_actc && (
            <Input label="Year it was refused (optional)" inputMode="numeric" maxLength={4} value={draft.denied_eic_actc_year} error={errors.denied_eic_actc_year} onChange={(event) => update('denied_eic_actc_year', event.target.value.replace(/\D/g, ''))} />
          )}
        </FieldGroup>
        <div className="space-y-1.5">
          <label htmlFor={`${formId}-notes`} className={FIELD_LABEL}>Notes for your team (optional)</label>
          <Textarea id={`${formId}-notes`} rows={3} value={draft.comments} onChange={(event) => update('comments', event.target.value)} />
        </div>
      </form>
    </TaxDialog>
  );
}
