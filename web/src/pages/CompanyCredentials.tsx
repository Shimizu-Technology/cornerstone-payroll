import { useEffect, useState, type FormEvent } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { UnsavedPayrollChangesGuard } from '@/components/routing/UnsavedPayrollChangesGuard';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { useAuth } from '@/contexts/AuthContext';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  credentialsApi,
  type CompanyCredentialsResponse,
  type CompanyCredentialTypeRecord,
  type CredentialCategory,
  type CredentialDerivedStatus,
  type HrOwnerParty,
} from '@/services/hr-policies-credentials';

const inGuam = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', dateStyle: 'medium' });
export const UNSAVED_CREDENTIAL_TYPE_MESSAGE = 'You have unsaved credential type changes. Leave without saving?';
const DEFAULT_TYPE_NAME = 'DPHSS Ordinary Health Certificate';
const DEFAULT_REMINDER_DAYS = '30, 7, 0';
const DEFAULT_RENEWAL_NOTE = 'Guam DPHSS ordinary health certificates are valid for 1 year from application; enter the printed dates shown on the certificate.';

const categoryLabels: Record<CredentialCategory, string> = {
  health_certificate: 'Health certificate',
  license: 'License',
  certification: 'Certification',
  permit: 'Permit',
  other: 'Other',
};

const statusLabels: Record<CredentialDerivedStatus, string> = {
  current: 'Current',
  expiring_soon: 'Expiring soon',
  expired: 'Expired',
  replaced: 'Replaced',
  waived: 'Waived',
  inactive: 'Inactive',
};

const statusVariants: Record<CredentialDerivedStatus, 'success' | 'warning' | 'danger' | 'outline'> = {
  current: 'success',
  expiring_soon: 'warning',
  expired: 'danger',
  replaced: 'outline',
  waived: 'outline',
  inactive: 'outline',
};

export function CompanyCredentials() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const audience: 'staff' | 'client' = isClient ? 'client' : 'staff';

  const [data, setData] = useState<CompanyCredentialsResponse | null>();
  const [error, setError] = useState('');
  // Results go straight to the toast, so a repeated identical save confirms again.
  const { notify } = useFeedback();
  const [attempt, setAttempt] = useState(0);
  const [creating, setCreating] = useState(false);

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    void credentialsApi.listCompany(audience, companyId, controller.signal)
      .then(result => {
        if (!controller.signal.aborted) {
          setData(Array.isArray(result?.credential_types) ? result : null);
        }
      })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (problem instanceof ApiError && (problem.status === 403 || problem.status === 404)) {
          setData(null);
        } else {
          setError(problem instanceof Error ? problem.message : 'Credentials could not be loaded.');
        }
      });
    return () => controller.abort();
  }, [audience, companyId, attempt]);

  function reload(message?: string) {
    setError('');
    if (message) notify({ tone: 'success', message });
    setCreating(false);
    setAttempt(value => value + 1);
  }

  async function archiveType(type: CompanyCredentialTypeRecord) {
    try {
      await credentialsApi.updateType(companyId, type.id, { status: 'archived' });
      reload(`Archived ${type.name}.`);
    } catch (problem) {
      notify({ tone: 'error', message: problem instanceof Error ? problem.message : 'Credential type could not be archived.' });
    }
  }

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Credentials & health certificates"
        description="Track printed issue and expiration dates, renewal history, and reminder schedules. Credentials never block payroll."
      />

      <div className="mx-auto max-w-5xl space-y-4 px-4 pb-8 sm:px-6">
        {error && <Alert role="alert" tone="error">{error}</Alert>}

        {data === undefined && !error && (
          <p role="status" className="text-sm text-neutral-600">Loading credentials…</p>
        )}

        {data === null && !error && (
          <Card>
            <CardContent className="py-6">
              <p className="text-sm text-neutral-700">
                Credentials are currently turned off for this client.
              </p>
              {!isClient && (
                <Link
                  to={`/companies/${companyId}/operating-profile`}
                  className="mt-3 inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline"
                >
                  Open client modules
                </Link>
              )}
            </CardContent>
          </Card>
        )}

        {data && (
          <>
            {!data.active && !data.turned_off_at && (
              <Alert tone="info">
                <strong>Credentials are not active yet.</strong> You can set up credential types before turning this module on. No employee credentials, renewal tasks, or expiry reminders are created until Credentials is turned on.
                {!isClient && (
                  <>
                    {' '}
                    <Link to={`/companies/${companyId}/operating-profile`} className="font-medium underline">
                      Open client modules
                    </Link>
                  </>
                )}
              </Alert>
            )}
            {data.turned_off_at && (
              <Alert tone="info">
                Credentials turned off on {inGuam.format(new Date(data.turned_off_at))}. Historical employee credentials remain read-only and no reminders are sent while off.
                {data.can_manage && ' Administrators can still configure credential types before turning Credentials back on.'}
                {!isClient && (
                  <>
                    {' '}
                    <Link to={`/companies/${companyId}/operating-profile`} className="font-medium underline">
                      Open client modules
                    </Link>
                  </>
                )}
              </Alert>
            )}

            <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
              <SummaryTile label="Active total" value={data.summary.total_active} />
              <SummaryTile label="Current" value={data.summary.current} />
              <SummaryTile label="Expiring soon" value={data.summary.expiring_soon} />
              <SummaryTile label="Expired" value={data.summary.expired} />
            </div>

            <Card>
              <CardHeader>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div>
                    <div className="flex flex-wrap items-center gap-2">
                      <CardTitle>Credential types</CardTitle>
                      {!data.active && !data.turned_off_at && <Badge variant="outline">Not active yet</Badge>}
                    </div>
                    <p className="text-sm text-neutral-600">
                      Guam DPHSS ordinary health certificates run one year from application; confirm printed dates per certificate.
                    </p>
                  </div>
                  {data.can_manage && !creating && (
                    <Button type="button" className="min-h-11" onClick={() => setCreating(true)}>
                      Add credential type
                    </Button>
                  )}
                </div>
              </CardHeader>
              <CardContent className="space-y-4">
                {data.can_manage && creating && (
                  <CreateCredentialTypeForm
                    companyId={companyId}
                    onSaved={name => reload(`Added ${name}.`)}
                    onCancel={() => setCreating(false)}
                  />
                )}

                {data.credential_types.length === 0 ? (
                  <p className="text-sm text-neutral-600">No credential types configured yet.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200">
                    {data.credential_types.map(type => {
                      const ownerLabel = type.owner_party === 'cornerstone'
                        ? 'Cornerstone'
                        : isClient ? 'You' : 'Client';
                      return (
                        <li key={type.id} className="flex flex-wrap items-start justify-between gap-3 py-3">
                          <div className="min-w-0 max-w-full space-y-1 [overflow-wrap:anywhere]">
                            <div className="flex flex-wrap items-center gap-2">
                              <h3 className="font-medium text-neutral-950">{type.name}</h3>
                              <Badge variant="outline">{categoryLabels[type.category]}</Badge>
                              <Badge variant={type.status === 'archived' ? 'outline' : 'success'}>
                                {type.status === 'archived' ? 'Archived' : 'Active'}
                              </Badge>
                            </div>
                            <p className="text-sm text-neutral-600">
                              Owner: {ownerLabel} · Reminders at {type.reminder_days.join(', ')} days before expiry
                            </p>
                            {type.renewal_note && (
                              <p className="text-sm text-neutral-600">{type.renewal_note}</p>
                            )}
                          </div>
                          {data.can_manage && type.status !== 'archived' && (
                            <Button
                              type="button"
                              variant="outline"
                              className="min-h-11"
                              onClick={() => void archiveType(type)}
                            >
                              Archive
                            </Button>
                          )}
                        </li>
                      );
                    })}
                  </ul>
                )}
              </CardContent>
            </Card>

            <Card>
              <CardHeader>
                <CardTitle>Active employee credentials</CardTitle>
              </CardHeader>
              <CardContent>
                {data.credentials.length === 0 ? (
                  <p className="text-sm text-neutral-600">
                    {!data.active && !data.turned_off_at
                      ? 'Employee credentials can be recorded once Credentials is turned on.'
                      : 'No active credentials recorded yet.'}
                  </p>
                ) : (
                  <ul className="divide-y divide-neutral-200">
                    {data.credentials.map(row => (
                      <li key={row.id} className="flex flex-wrap items-center justify-between gap-3 py-3 text-sm">
                        <div className="min-w-0 space-y-0.5 break-words">
                          <div className="flex flex-wrap items-center gap-2">
                            <Link
                              to={`/companies/${companyId}/employees/${row.employee_id}`}
                              className="font-medium text-primary-700 underline"
                            >
                              {row.employee_name}
                            </Link>
                            <span className="text-neutral-700">· {row.credential_type_name}</span>
                          </div>
                          <p className="text-neutral-600">
                            Issued {formatDate(row.issued_on)}
                            {row.expires_on ? ` · Expires ${formatDate(row.expires_on)}` : ' · No expiration date'}
                          </p>
                        </div>
                        <Badge variant={statusVariants[row.derived_status]}>
                          {statusLabels[row.derived_status]}
                        </Badge>
                      </li>
                    ))}
                  </ul>
                )}
              </CardContent>
            </Card>
          </>
        )}
      </div>
    </div>
  );
}

function SummaryTile({ label, value }: { label: string; value: number }) {
  return (
    <div className="rounded-xl border border-neutral-200 bg-white p-3">
      <p className="text-xs font-medium text-neutral-600">{label}</p>
      <p className="mt-1 text-2xl font-semibold text-neutral-950">{value}</p>
    </div>
  );
}

function isCredentialTypeFormDirty(form: HTMLFormElement): boolean {
  const data = new FormData(form);
  return String(data.get('name') ?? DEFAULT_TYPE_NAME) !== DEFAULT_TYPE_NAME
    || String(data.get('category') ?? 'health_certificate') !== 'health_certificate'
    || String(data.get('owner_party') ?? 'client') !== 'client'
    || String(data.get('reminder_days') ?? DEFAULT_REMINDER_DAYS) !== DEFAULT_REMINDER_DAYS
    || String(data.get('renewal_note') ?? DEFAULT_RENEWAL_NOTE) !== DEFAULT_RENEWAL_NOTE;
}

function CreateCredentialTypeForm({ companyId, onSaved, onCancel }: {
  companyId: number;
  onSaved: (name: string) => void;
  onCancel: () => void;
}) {
  const [saving, setSaving] = useState(false);
  const [dirty, setDirty] = useState(false);
  const [error, setError] = useState('');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const name = String(form.get('name') ?? '').trim();
    const rawDays = String(form.get('reminder_days') ?? DEFAULT_REMINDER_DAYS)
      .split(',')
      .map(part => Number(part.trim()))
      .filter(value => Number.isInteger(value) && value >= 0);

    setSaving(true);
    setError('');
    try {
      await credentialsApi.createType(companyId, {
        name,
        category: String(form.get('category') ?? 'health_certificate') as CredentialCategory,
        owner_party: String(form.get('owner_party') ?? 'client') as HrOwnerParty,
        applies_to: { scope: 'assigned_only' },
        reminder_days: rawDays.length ? rawDays : [30, 7, 0],
        renewal_note: String(form.get('renewal_note') ?? '').trim() || undefined,
      });
      setDirty(false);
      onSaved(name);
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'Credential type could not be created.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <form
      onChange={event => setDirty(isCredentialTypeFormDirty(event.currentTarget))}
      onSubmit={event => void submit(event)}
      className="space-y-3 rounded-lg border border-neutral-200 p-3"
      aria-label="New credential type"
    >
      <UnsavedPayrollChangesGuard dirty={dirty} message={UNSAVED_CREDENTIAL_TYPE_MESSAGE} />
      <h4 className="font-medium text-neutral-950">Add credential type</h4>
      <fieldset disabled={saving} className="space-y-3">
        <Input
          name="name"
          label="Credential type name"
          defaultValue={DEFAULT_TYPE_NAME}
          required
          maxLength={160}
        />
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
          <label className="block text-sm font-medium">
            Category
            <select name="category" defaultValue="health_certificate" className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
              <option value="health_certificate">Health certificate</option>
              <option value="license">License</option>
              <option value="certification">Certification</option>
              <option value="permit">Permit</option>
              <option value="other">Other</option>
            </select>
          </label>
          <label className="block text-sm font-medium">
            Owner
            <select name="owner_party" defaultValue="client" className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
              <option value="client">Client</option>
              <option value="cornerstone">Cornerstone</option>
            </select>
          </label>
          <Input name="reminder_days" label="Reminder days before expiry" defaultValue={DEFAULT_REMINDER_DAYS} required />
        </div>
        <label className="block text-sm font-medium">
          Renewal guidance (optional)
          <textarea
            name="renewal_note"
            rows={2}
            maxLength={1000}
            defaultValue={DEFAULT_RENEWAL_NOTE}
            className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
          />
        </label>
        {error && <Alert role="alert" tone="error">{error}</Alert>}
        <div className="flex flex-wrap gap-2">
          <Button type="submit" className="min-h-11">{saving ? 'Saving…' : 'Save credential type'}</Button>
          <Button type="button" variant="outline" className="min-h-11" onClick={onCancel}>Cancel</Button>
        </div>
      </fieldset>
    </form>
  );
}
