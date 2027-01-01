import { formatPhone } from '@/lib/display-phone';
import { EmployerFilingSettings, type ContactEditRequest } from './EmployerFilingSettings';
import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { clientDetailsEditPath } from '@/lib/routes';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { companiesApi } from '@/services/api';
import { IssueList } from '@/components/year-end/StepCard';
import type { YearEndChecklist, ActiveYearEndStep } from '@/lib/year-end';
import { useStillMounted } from './useStillMounted';
import { AddressChangeList, SSA_ADDRESS_WIDTH, SsaAddressForm } from './SsaFilingAddress';

type EmployerStepData = ActiveYearEndStep<'employer'>;
type Field = 'filing_contact_name' | 'ein' | 'address_line1' | 'address_line2' | 'city' | 'state' | 'zip' | 'phone' | 'email';

const LABELS: Record<Field, string> = {
  filing_contact_name: 'Employer filing contact name',
  ein: 'EIN',
  address_line1: 'Street address',
  address_line2: 'Suite or unit (optional)',
  city: 'City',
  state: 'State',
  zip: 'ZIP',
  phone: 'Phone',
  email: 'Email',
};

/** The employer's e-file street lines next to the stored ones, with the Address for SSA filing form. */
function EmployerSsaAddress({ checklist, step, onSaved }: {
  checklist: YearEndChecklist;
  step: EmployerStepData;
  onSaved: (message: string) => Promise<void>;
}): ReactElement | null {
  const changes = step.data.efile_address_changes ?? [];
  const tooLong = step.issues.some((issue) => issue.field === 'ssa_address');
  const [editing, setEditing] = useState(tooLong);
  const stillMounted = useStillMounted();
  // A newly too-long address opens the form; one that now fits closes it.
  useEffect(() => { setEditing(tooLong); }, [tooLong]);
  if (!checklist.files_w2 || (changes.length === 0 && !tooLong)) return null;
  const hasSsaAddress = Boolean(step.data.ssa_address_line1 || step.data.ssa_address_line2);

  return (
    <div className="space-y-2">
      <h3 className="text-sm font-semibold text-neutral-900">Address lines for the SSA e-file</h3>
      <p className="text-sm text-neutral-600">
        The SSA e-file allows {SSA_ADDRESS_WIDTH} characters per address line, so longer lines are written with USPS abbreviations. Check them. Only the e-file changes.
      </p>
      {changes.length > 0 && <AddressChangeList changes={changes} />}
      {!editing && !checklist.company.test_workspace && (
        <Button size="sm" variant="outline" onClick={() => setEditing(true)}>{hasSsaAddress ? 'Change' : 'Add'} address for SSA filing</Button>
      )}
      {editing && !checklist.company.test_workspace && (
        <SsaAddressForm
          name={step.data.name}
          initial={{ ssa_address_line1: step.data.ssa_address_line1 ?? null, ssa_address_line2: step.data.ssa_address_line2 ?? null }}
          onCancel={tooLong ? undefined : () => setEditing(false)}
          onSave={async (values) => {
            await companiesApi.update(checklist.company.id, values, checklist.company.id);
            if (!stillMounted()) return;
            setEditing(false);
            await onSaved('Saved the employer address for SSA filing.');
          }}
        />
      )}
    </div>
  );
}

const CONTACT_EDIT_NAMES: Record<string, string> = {
  filing_contact_name: 'Edit employer filing contact name',
  phone: 'Edit employer phone',
  email: 'Edit employer email',
};

/** Shows only the missing groups as inputs; saving uses the client's own edit permissions. */
export function EmployerStep({ checklist, step, onSaved }: {
  checklist: YearEndChecklist;
  step: EmployerStepData;
  onSaved: (message: string) => Promise<void>;
}): ReactElement {
  const missing = new Set(step.issues.map((issue) => issue.field));
  const fields: Field[] = [
    ...(missing.has('ein') ? ['ein' as const] : []),
    ...(missing.has('address') ? ['address_line1' as const, 'address_line2' as const, 'city' as const, 'state' as const, 'zip' as const] : []),
    ...(!checklist.files_w2 && missing.has('phone') ? ['phone' as const] : []),
    ...(!checklist.files_w2 && missing.has('email') ? ['email' as const] : []),
  ];
  const [editable, setEditable] = useState<string[] | null>(null);
  // A failed lookup is not "read-only": say so and let the user try again.
  const [permissionError, setPermissionError] = useState(false);
  const [lookupAttempt, setLookupAttempt] = useState(0);
  const [values, setValues] = useState<Record<Field, string>>(() => ({
    filing_contact_name: step.data.filing_contact_name ?? '',
    ein: step.data.ein ?? '',
    address_line1: step.data.address_line1 ?? '',
    address_line2: step.data.address_line2 ?? '',
    city: step.data.city ?? '',
    state: step.data.state ?? '',
    zip: step.data.zip ?? '',
    phone: step.data.phone ?? '',
    email: step.data.email ?? '',
  }));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const stillMounted = useStillMounted();
  // With W-2s, the contact name, phone and email are changed in the filing
  // settings form below, so each of their issues gets an Edit that opens it.
  const [contactEdit, setContactEdit] = useState<ContactEditRequest | null>(null);
  const hasContactIssue = checklist.files_w2 && step.issues.some((issue) => issue.field && CONTACT_EDIT_NAMES[issue.field]);
  const issueAction = (issue: EmployerStepData['issues'][number]) => (
    checklist.files_w2 && issue.field && CONTACT_EDIT_NAMES[issue.field] && editable?.includes(issue.field) ? (
      <Button size="sm" variant="outline" className="ml-auto shrink-0 self-start" aria-label={CONTACT_EDIT_NAMES[issue.field]}
        onClick={() => setContactEdit({ field: issue.field as ContactEditRequest['field'], at: Date.now() })}>
        Edit
      </Button>
    ) : null
  );
  const filingSettings = checklist.files_w2 && (
    <EmployerFilingSettings initialKind={step.data.kind_of_employer} companyId={checklist.company.id} onSaved={onSaved} editRequest={contactEdit} />
  );

  useEffect(() => {
    if (checklist.company.test_workspace && fields.length === 0 && !hasContactIssue) return;
    let active = true;
    setPermissionError(false);
    void companiesApi.get(checklist.company.id, checklist.company.id)
      .then((response) => { if (active) setEditable(response.company.editable_fields ?? []); })
      .catch(() => { if (active) setPermissionError(true); });
    return () => { active = false; };
  }, [checklist.company.id, checklist.company.test_workspace, fields.length, hasContactIssue, lookupAttempt]);

  const address = (step.data.printed_address ?? [step.data.address_line1, step.data.address_line2, [step.data.city, step.data.state, step.data.zip].filter(Boolean).join(' ')].filter(Boolean)).join('\n');
  const editLink = (field: 'name' | 'ein' | 'address_line1', label: string) => (
    !checklist.company.test_workspace && editable?.includes(field) && (
      <Link className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2" to={clientDetailsEditPath(checklist.company.id, field)}>{label}</Link>
    )
  );
  const summary = (
    <dl className="grid gap-3 text-sm sm:grid-cols-2">
      <div><dt className="text-xs font-semibold text-neutral-600">Legal name on the forms</dt><dd className="text-neutral-950 [overflow-wrap:anywhere]">{step.data.name || 'Missing'}<br />{editLink('name', 'Edit legal name')}</dd></div>
      <div><dt className="text-xs font-semibold text-neutral-600">EIN on the forms</dt><dd className="text-neutral-950">{step.data.printed_ein ?? (step.data.ein || 'Missing')}<br />{editLink('ein', 'Edit EIN')}</dd></div>
      <div><dt className="text-xs font-semibold text-neutral-600">Address on the forms</dt><dd className="text-neutral-950 [overflow-wrap:anywhere]"><span className="whitespace-pre-line">{address || 'Missing'}</span><br />{editLink('address_line1', 'Edit address')}</dd></div>
      <div><dt className="text-xs font-semibold text-neutral-600">Contact</dt><dd className="text-neutral-950 [overflow-wrap:anywhere]">{[formatPhone(step.data.phone), step.data.email].filter(Boolean).join(' · ') || 'Missing'}</dd></div>
    </dl>
  );
  const ssaAddress = <EmployerSsaAddress checklist={checklist} step={step} onSaved={onSaved} />;
  const editLookup = permissionError ? (
    <div role="alert" className="rounded-xl border border-danger-200 bg-danger-50/40 p-3">
      <p className="text-sm text-danger-800">Could not check which employer details you can edit. Check your connection and try again.</p>
      <Button size="sm" variant="outline" className="mt-2" onClick={() => setLookupAttempt((attempt) => attempt + 1)}>Try again</Button>
    </div>
  ) : editable === null ? (
    <p className="text-sm text-neutral-600" role="status">Checking what you can edit…</p>
  ) : null;
  // Only people who may change a contact detail get its Edit; tell everyone else who can.
  const contactNote = hasContactIssue && editable && step.issues.some((issue) => (
    issue.field && CONTACT_EDIT_NAMES[issue.field] && !editable.includes(issue.field)
  )) ? (
    <p className="text-sm text-neutral-700">A manager or admin can change the filing contact on this page.</p>
  ) : null;
  if (fields.length === 0) return <>{summary}<IssueList issues={step.issues} action={issueAction} />{contactNote}{(hasContactIssue || permissionError) && editLookup}{ssaAddress}{filingSettings}</>;

  const editableFields = fields.filter((field) => editable?.includes(field));
  const lockedFields = editable ? fields.filter((field) => !editable.includes(field)) : [];

  async function save() {
    setSaving(true);
    setError(null);
    try {
      const changes = Object.fromEntries(editableFields.map((field) => [field, values[field].trim()]));
      await companiesApi.update(checklist.company.id, changes, checklist.company.id);
      if (!stillMounted()) return;
      await onSaved('Saved the employer details.');
    } catch (err) {
      if (stillMounted()) setError(err instanceof Error ? err.message : 'Could not save the employer details.');
    } finally {
      if (stillMounted()) setSaving(false);
    }
  }

  return (
    <div className="space-y-4">
      {summary}
      <IssueList issues={step.issues} action={issueAction} />
      {contactNote}
      {ssaAddress}
      {filingSettings}
      {editLookup ?? (
        <>
          {editableFields.length > 0 && (
            <form
              className="space-y-4"
              onSubmit={(event) => { event.preventDefault(); void save(); }}
            >
              <div className="grid gap-3 sm:grid-cols-2">
                {editableFields.map((field) => (
                  <Input
                    key={field}
                    label={LABELS[field]}
                    value={values[field]}
                    onChange={(event) => setValues((current) => ({ ...current, [field]: event.target.value }))}
                    required={field !== 'address_line2'}
                    type={field === 'email' ? 'email' : field === 'phone' ? 'tel' : 'text'}
                    inputMode={field === 'ein' || field === 'zip' ? 'numeric' : undefined}
                    placeholder={field === 'ein' ? '12-3456789' : field === 'state' ? 'GU' : undefined}
                    autoComplete="off"
                    disabled={saving}
                  />
                ))}
              </div>
              {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
              <Button type="submit" loading={saving} loadingLabel="Saving…">Save employer details</Button>
            </form>
          )}
          {lockedFields.length > 0 && (
            <p className="text-sm text-neutral-700">
              {lockedFields.includes('ein') ? 'A manager or admin adds the EIN' : 'A manager or admin updates these details'} in{' '}
              <Link to="/settings/clients" className="font-semibold text-primary-700 underline">Client Management</Link>.
            </p>
          )}
        </>
      )}
    </div>
  );
}
