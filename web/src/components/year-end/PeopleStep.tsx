import { useState, type ReactElement } from 'react';
import { Link, useLocation } from 'react-router';
import { ArrowRight } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { employeesApi } from '@/services/api';
import { contractorW9EntryPath, employeeEditPath } from '@/lib/routes';
import { personAnchor, type YearEndChecklist, type YearEndPerson, type ActiveYearEndStep, type YearEndIssue, type YearEndEmployeeAddressChanges, ADDRESS_LINE_LABELS } from '@/lib/year-end';
import { useStillMounted } from './useStillMounted';
import { LinkedChecksList, OneOffPayeeList, SmallerOneOffPayeeList } from './OneOffPayees';
import { AddressChangeList, SSA_ADDRESS_WIDTH, SsaAddressForm } from './SsaFilingAddress';

type PeopleStepData = ActiveYearEndStep<'people'>;
const PAGE_SIZE = 20;

function missingLabel(person: YearEndPerson): string {
  const ids = person.kind === 'contractor' ? 'Social Security number or EIN' : 'Social Security number';
  return person.missing_fields.map((field) => (field === 'ssn' ? ids : 'address')).join(' and ');
}

function AddressForm({ person, companyId, onSaved, onCancel }: {
  person: YearEndPerson;
  companyId: number;
  onSaved: (message: string) => Promise<void>;
  onCancel: () => void;
}): ReactElement {
  const [values, setValues] = useState({
    address_line1: person.address_line1 ?? '',
    address_line2: person.address_line2 ?? '',
    city: person.city ?? '',
    state: person.state ?? 'GU',
    zip: person.zip ?? '',
  });
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const stillMounted = useStillMounted();
  const field = (key: keyof typeof values, label: string, extra: Partial<Parameters<typeof Input>[0]> = {}) => (
    <Input
      label={label}
      value={values[key]}
      onChange={(event) => setValues((current) => ({ ...current, [key]: event.target.value }))}
      disabled={saving}
      required={key !== 'address_line2'}
      autoComplete="off"
      {...extra}
    />
  );

  return (
    <form
      className="mt-3 space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/70 p-3"
      onSubmit={async (event) => {
        event.preventDefault();
        setSaving(true);
        setError(null);
        try {
          const trimmed = Object.fromEntries(Object.entries(values).map(([key, value]) => [key, value.trim()]));
          await employeesApi.update(person.employee_id, trimmed, companyId);
          if (!stillMounted()) return;
          await onSaved(`Saved ${person.name}'s address.`);
        } catch (err) {
          if (!stillMounted()) return;
          setError(err instanceof Error ? err.message : 'Could not save the address.');
        } finally {
          if (stillMounted()) setSaving(false);
        }
      }}
    >
      <div className="grid gap-3 sm:grid-cols-2">
        {field('address_line1', 'Street address')}
        {field('address_line2', 'Unit (optional)')}
        {field('city', 'City')}
        <div className="grid grid-cols-2 gap-3">
          {field('state', 'State')}
          {field('zip', 'ZIP', { inputMode: 'numeric' })}
        </div>
      </div>
      {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
      <div className="flex flex-col gap-2 sm:flex-row">
        <Button type="submit" size="sm" loading={saving} loadingLabel="Saving…">Save address</Button>
        <Button type="button" size="sm" variant="ghost" onClick={onCancel} disabled={saving}>Cancel</Button>
      </div>
    </form>
  );
}

function PersonRow({ person, companyId, canEditInline, returnTo, onSaved }: {
  person: YearEndPerson;
  companyId: number;
  canEditInline: boolean;
  returnTo: string;
  onSaved: (message: string) => Promise<void>;
}): ReactElement {
  const [editing, setEditing] = useState(false);
  // Every employee save re-checks the SSN, so only an address-only gap can be fixed here.
  const addressOnly = canEditInline && person.missing_fields.length === 1 && person.missing_fields[0] === 'address';

  const address = person.printed_address ?? [
    person.address_line1, person.address_line2,
    [person.city, person.state, person.zip].filter(Boolean).join(' '),
  ].filter(Boolean);
  const contractor = person.kind === 'contractor';
  const printedName = person.printed_name?.filter(Boolean).join('\n') || person.name;
  const idLabel = person.tax_id_type === 'EIN' ? 'EIN' : person.tax_id_type === 'SSN' || !contractor ? 'SSN' : 'Tax ID';

  return (
    <li id={personAnchor(person.kind, person.employee_id)} className="scroll-mt-28 py-3">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
        <div className="min-w-0">
          <p className="whitespace-pre-line font-medium text-neutral-950 [overflow-wrap:anywhere]">{printedName}</p>
          <p className="mt-0.5 text-sm text-neutral-700">
            {contractor ? '1099' : 'W-2'} · {idLabel} {person.tax_id_last4 ? `ending in ${person.tax_id_last4}` : 'missing'}
          </p>
          {address.length > 0 && <p className="mt-1 whitespace-pre-line text-sm text-neutral-700 [overflow-wrap:anywhere]">{address.join('\n')}</p>}
          {person.missing_fields.length > 0 && <Badge variant="warning" className="mt-1">Missing {missingLabel(person)}</Badge>}
          {person.details_checked === false && <p className="mt-1 text-sm text-warning-900">We didn&rsquo;t check this person&rsquo;s number and address. Please check them yourself.</p>}
          {contractor && person.w9_on_file !== null && person.w9_on_file !== undefined && (
            <p className="mt-1 text-sm text-neutral-700">{person.w9_on_file ? 'W-9 on file' : 'W-9 not on file'}</p>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-x-4 gap-y-2 sm:shrink-0">
          {addressOnly && !editing && (
            <Button size="sm" onClick={() => setEditing(true)} aria-label={`Add address for ${person.name}`}>Add address</Button>
          )}
          <Link
            to={employeeEditPath(companyId, person.employee_id, { returnTo })}
            aria-label={`Open ${person.name}`}
            className="inline-flex min-h-11 items-center gap-1 rounded-full text-sm font-semibold text-primary-800 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9"
          >
            {contractor ? 'Open contractor' : 'Open employee'}<ArrowRight className="h-4 w-4" aria-hidden="true" />
          </Link>
        </div>
      </div>
      {editing && <AddressForm person={person} companyId={companyId} onSaved={onSaved} onCancel={() => setEditing(false)} />}
    </li>
  );
}

/** Saves an employee's Address for SSA filing lines; the stored address is untouched. */
function EmployeeSsaAddressForm({ employeeId, name, initial, companyId, onSaved, onCancel }: {
  employeeId: number;
  name: string;
  initial: Pick<YearEndEmployeeAddressChanges, 'ssa_address_line1' | 'ssa_address_line2'>;
  companyId: number;
  onSaved: (message: string) => Promise<void>;
  onCancel: () => void;
}): ReactElement {
  const stillMounted = useStillMounted();
  return (
    <SsaAddressForm
      name={name}
      initial={initial}
      onCancel={onCancel}
      onSave={async (values) => {
        await employeesApi.update(employeeId, values, companyId);
        if (!stillMounted()) return;
        onCancel();
        await onSaved(`Saved ${name}'s address for SSA filing.`);
      }}
    />
  );
}

function EfileIssueRow({ issue, entry, companyId, canEditInline, returnTo, onSaved }: {
  issue: YearEndIssue;
  entry: YearEndEmployeeAddressChanges | undefined;
  companyId: number;
  canEditInline: boolean;
  returnTo: string;
  onSaved: (message: string) => Promise<void>;
}): ReactElement {
  const [editing, setEditing] = useState(false);
  const name = entry?.name ?? 'this employee';
  const line = issue.address_line ? ` (${ADDRESS_LINE_LABELS[issue.address_line].toLowerCase()})` : '';
  const canAddSsaAddress = canEditInline && issue.field === 'ssa_address' && issue.employee_id !== undefined;

  return (
    <li>
      <p className="[overflow-wrap:anywhere]">{issue.message}</p>
      <div className="mt-1 flex flex-wrap items-center gap-x-4 gap-y-2">
        {canAddSsaAddress && !editing && (
          <Button size="sm" onClick={() => setEditing(true)} aria-label={`Add address for SSA filing${line} for ${name}`}>Add address for SSA filing</Button>
        )}
        {issue.employee_id && <Link to={employeeEditPath(companyId, issue.employee_id, { returnTo })}>Edit employee</Link>}
      </div>
      {editing && issue.employee_id !== undefined && (
        <EmployeeSsaAddressForm
          employeeId={issue.employee_id}
          name={name}
          initial={{ ssa_address_line1: entry?.ssa_address_line1 ?? null, ssa_address_line2: entry?.ssa_address_line2 ?? null }}
          companyId={companyId}
          onSaved={onSaved}
          onCancel={() => setEditing(false)}
        />
      )}
    </li>
  );
}

function AddressChangeRow({ entry, companyId, canEditInline, returnTo, onSaved }: {
  entry: YearEndEmployeeAddressChanges;
  companyId: number;
  /** False when the row's issue above already offers the form. */
  canEditInline: boolean;
  returnTo: string;
  onSaved: (message: string) => Promise<void>;
}): ReactElement {
  const [editing, setEditing] = useState(false);
  const hasSsaAddress = Boolean(entry.ssa_address_line1 || entry.ssa_address_line2);

  return (
    <li className="py-3">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-2">
          <p className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{entry.name}</p>
          <AddressChangeList changes={entry.changes} />
        </div>
        <div className="flex flex-col gap-2 sm:flex-row sm:shrink-0">
          {canEditInline && !editing && (
            <Button size="sm" variant="outline" onClick={() => setEditing(true)} aria-label={`${hasSsaAddress ? 'Change' : 'Add'} address for SSA filing for ${entry.name}`}>
              {hasSsaAddress ? 'Change' : 'Add'} address for SSA filing
            </Button>
          )}
          <Link
            to={employeeEditPath(companyId, entry.employee_id, { returnTo })}
            aria-label={`Open ${entry.name}`}
            className="inline-flex min-h-11 items-center justify-center gap-1 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9"
          >
            Open employee<ArrowRight className="h-4 w-4" aria-hidden="true" />
          </Link>
        </div>
      </div>
      {editing && (
        <EmployeeSsaAddressForm employeeId={entry.employee_id} name={entry.name} initial={entry} companyId={companyId} onSaved={onSaved} onCancel={() => setEditing(false)} />
      )}
    </li>
  );
}

/** Every W-2 employee whose e-file street lines differ from the stored address, for staff to check before filing. */
function AddressChangesList({ entries, issueEmployeeIds, companyId, canEditInline, returnTo, onSaved }: {
  entries: YearEndEmployeeAddressChanges[];
  /** Employees whose too-long address issue already offers the form. */
  issueEmployeeIds: Set<number>;
  companyId: number;
  canEditInline: boolean;
  returnTo: string;
  onSaved: (message: string) => Promise<void>;
}): ReactElement | null {
  const [shown, setShown] = useState(PAGE_SIZE);
  if (entries.length === 0) return null;
  return (
    <div>
      <h3 className="text-sm font-semibold text-neutral-900">Address lines for the SSA e-file ({entries.length})</h3>
      <p className="text-sm text-neutral-600">
        The SSA e-file allows {SSA_ADDRESS_WIDTH} characters per address line, so longer lines are written with USPS abbreviations. Check each one. Only the e-file changes.
      </p>
      <ul className="divide-y divide-neutral-200">
        {entries.slice(0, shown).map((entry) => (
          <AddressChangeRow key={entry.employee_id} entry={entry} companyId={companyId} canEditInline={canEditInline && !issueEmployeeIds.has(entry.employee_id)} returnTo={returnTo} onSaved={onSaved} />
        ))}
      </ul>
      {entries.length > shown && (
        <Button size="sm" variant="outline" className="mt-2" onClick={() => setShown(entries.length)}>Show all {entries.length}</Button>
      )}
    </div>
  );
}

function PeopleList({ people, companyId, canEditInline, returnTo, onSaved }: {
  people: YearEndPerson[];
  companyId: number;
  canEditInline: boolean;
  returnTo: string;
  onSaved: (message: string) => Promise<void>;
}): ReactElement | null {
  const { hash } = useLocation();
  const [search, setSearch] = useState('');
  // Coming back from someone's record lands on their row, so it has to be in the list.
  const [showAll, setShowAll] = useState(() => people.findIndex((person) => hash === `#${personAnchor(person.kind, person.employee_id)}`) >= PAGE_SIZE);
  if (people.length === 0) return null;
  const query = search.trim().toLowerCase();
  const matching = query
    ? people.filter((person) => [person.name, ...(person.printed_name ?? [])].some((name) => name?.toLowerCase().includes(query)))
    : people;
  const checked = people.filter((person) => person.details_checked !== false);
  return (
    <div>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="text-sm font-semibold text-neutral-900">People on the forms ({people.length})</h3>
        {people.length > PAGE_SIZE && !query && (
          <Button size="sm" variant="outline" className="min-h-11 min-w-32" aria-expanded={showAll} aria-controls="year-end-people-list" onClick={() => setShowAll((value) => !value)}>
            {showAll ? `Show first ${PAGE_SIZE}` : `Show all ${people.length}`}
          </Button>
        )}
      </div>
      <p className="mt-1 text-sm text-neutral-700">
        {checked.length > 0 && <>We checked for a valid SSN or tax ID and a full address{checked.some((person) => person.kind === 'contractor') ? ', and a W-9 for contractors' : ''}. </>}
        Compare the name, the last four digits and the address with their paperwork.
      </p>
      {people.length > 10 && (
        <div className="mt-3 sm:max-w-sm">
          <Input label="Find a person" type="search" value={search} onChange={(event) => setSearch(event.target.value)} autoComplete="off" />
        </div>
      )}
      {query && matching.length === 0 && <p role="status" className="py-3 text-sm text-neutral-700">No one on the forms matches “{search.trim()}”.</p>}
      <ul id="year-end-people-list" className="divide-y divide-neutral-200">
        {(showAll || query ? matching : matching.slice(0, PAGE_SIZE)).map((person) => (
          <PersonRow key={`${person.kind}-${person.employee_id}`} person={person} companyId={companyId} canEditInline={canEditInline} returnTo={`${returnTo}#${personAnchor(person.kind, person.employee_id)}`} onSaved={onSaved} />
        ))}
      </ul>
    </div>
  );
}

export function PeopleStep({ checklist, step, onSaved, onRefresh }: {
  checklist: YearEndChecklist;
  step: PeopleStepData;
  onSaved: (message: string) => Promise<void>;
  onRefresh: () => Promise<void>;
}): ReactElement {
  const location = useLocation();
  const page = `${location.pathname}${location.search}`;
  const returnTo = `${page}#step-people`;
  const { people_for_forms: peopleForForms, employees = [], contractors = [] } = step.data;
  const oneOffPayees = step.data.one_off_payees ?? [];
  const duplicates = step.data.duplicate_tins ?? [];
  const linked = step.data.linked_checks ?? [];
  const smaller = step.data.smaller_one_off_payees ?? [];
  const w9Missing = step.data.w9_missing ?? [];
  const candidates = step.data.link_candidates ?? [];
  const efileIssues = step.issues.filter((issue) => issue.code === 'EMPLOYEE_EFILE_INVALID');
  const addressChanges = step.data.efile_address_changes ?? [];
  const canEditInline = !checklist.company.test_workspace;
  const addressChangesList = (
    <AddressChangesList
      entries={addressChanges}
      issueEmployeeIds={new Set(efileIssues.filter((issue) => issue.field === 'ssa_address').flatMap((issue) => issue.employee_id ?? []))}
      companyId={checklist.company.id}
      canEditInline={canEditInline}
      returnTo={returnTo}
      onSaved={onSaved}
    />
  );

  const people = [...(peopleForForms ?? [...employees, ...contractors])].sort((a, b) => (
    Number(Boolean(b.needs_attention ?? b.missing_fields.length)) - Number(Boolean(a.needs_attention ?? a.missing_fields.length))
  ));

  return (
    <div className="space-y-5">
      {people.length === 0 && oneOffPayees.length === 0 && !step.data.contractor_error && <p className="text-sm text-neutral-700">No employees or contractors have forms to check.</p>}
      {efileIssues.length > 0 && <ul className="space-y-3 text-sm">{efileIssues.map((issue, index) => (
        <EfileIssueRow
          key={`${issue.employee_id}-${index}`}
          issue={issue}
          entry={addressChanges.find((entry) => entry.employee_id === issue.employee_id)}
          companyId={checklist.company.id}
          canEditInline={canEditInline}
          returnTo={returnTo}
          onSaved={onSaved}
        />
      ))}</ul>}
      <PeopleList people={people} companyId={checklist.company.id} canEditInline={canEditInline} returnTo={page} onSaved={onSaved} />
      {addressChangesList}
      {w9Missing.length > 0 && (
        <div>
          <h3 className="text-sm font-semibold text-neutral-900">W-9 not on file ({w9Missing.length})</h3>
          <p className="text-sm text-neutral-600">Once you have a signed W-9, check W-9 on file and save the contractor&rsquo;s record.</p>
          <ul className="divide-y divide-neutral-200">
            {w9Missing.map((person) => (
              <li key={person.employee_id} id={`w9-${person.employee_id}`} className="flex scroll-mt-28 flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
                <div className="min-w-0">
                  <p className="font-medium text-neutral-950 [overflow-wrap:anywhere]">{person.name}</p>
                  <Badge variant="warning" className="mt-1">W-9 not on file</Badge>
                </div>
                <Link
                  to={contractorW9EntryPath(checklist.company.id, person.employee_id, { returnTo })}
                  aria-label={`Go to W-9 on file for ${person.name}`}
                  className="inline-flex min-h-11 items-center justify-center gap-1 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9 sm:shrink-0"
                >
                  Go to W-9 on file<ArrowRight className="h-4 w-4" aria-hidden="true" />
                </Link>
              </li>
            ))}
          </ul>
        </div>
      )}
      {duplicates.length > 0 && (
        <div>
          <h3 className="text-sm font-semibold text-neutral-900">1099 payees sharing one TIN ({duplicates.length})</h3>
          <p className="text-sm text-neutral-600">Each record would get its own 1099, so one person would get two. Open both and correct the wrong TIN.</p>
          <ul className="divide-y divide-neutral-200">
            {duplicates.map((group) => (
              <li key={group.map((person) => person.employee_id).join('-')} className="flex flex-col gap-2 py-3 sm:flex-row sm:flex-wrap sm:items-center">
                <Badge variant="warning" className="self-start">Same TIN</Badge>
                {group.map((person) => (
                  <Link
                    key={person.employee_id}
                    to={employeeEditPath(checklist.company.id, person.employee_id, { returnTo })}
                    className="inline-flex min-h-11 items-center gap-1 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-800 hover:border-primary-300 hover:text-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9"
                  >
                    Open {person.name}<ArrowRight className="h-4 w-4" aria-hidden="true" />
                  </Link>
                ))}
              </li>
            ))}
          </ul>
        </div>
      )}
      <OneOffPayeeList checklist={checklist} payees={oneOffPayees} candidates={candidates} onSaved={onSaved} onRefresh={onRefresh} />
      <SmallerOneOffPayeeList checklist={checklist} payees={smaller} candidates={candidates} onSaved={onSaved} onRefresh={onRefresh} />
      <LinkedChecksList checklist={checklist} groups={linked} onSaved={onSaved} />
      {step.data.contractor_error && <p className="text-sm text-danger-700">{step.data.contractor_error}</p>}
    </div>
  );
}
