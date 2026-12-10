import { useEffect, useState, type FormEvent } from 'react';
import { useFeedback, ActionFeedback } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  credentialsApi,
  type CompanyCredentialTypeRecord,
  type CredentialDerivedStatus,
  type EmployeeCredentialRecord,
  type EmployeeCredentialsResponse,
  type LinkableDocumentOption,
} from '@/services/hr-policies-credentials';

const inGuam = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', dateStyle: 'medium' });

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

interface Props {
  companyId: number;
  employeeId: number;
  audience: 'staff' | 'client';
  onChanged?: () => void;
}

export function EmployeeCredentialsCard({ companyId, employeeId, audience, onChanged }: Props) {
  const [data, setData] = useState<EmployeeCredentialsResponse>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [adding, setAdding] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    void credentialsApi.employeeList(audience, companyId, employeeId, controller.signal)
      .then(result => {
        if (!controller.signal.aborted) setData(Array.isArray(result?.credentials) ? result : undefined);
      })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (problem instanceof ApiError && (problem.status === 403 || problem.status === 404)) {
          setData(undefined);
        } else {
          setError('Credentials could not be loaded.');
        }
      });
    return () => controller.abort();
  }, [audience, companyId, employeeId, attempt]);

  function reload() {
    setError('');
    setAdding(false);
    setAttempt(value => value + 1);
    onChanged?.();
  }

  if (error) {
    return (
      <Alert tone="error">
        <span role="alert">{error}</span>
        <Button type="button" variant="outline" className="ml-2" onClick={reload}>Retry</Button>
      </Alert>
    );
  }

  if (!data) return null;
  const writableTypes = data.credential_types.filter(type => type.writable);
  if (!data.active && !data.credentials.length) return null;
  if (!data.credentials.length && !writableTypes.length) return null;

  return (
    <Card>
      <CardHeader>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div>
            <CardTitle>Credentials &amp; health certificates</CardTitle>
            <p className="text-sm text-neutral-600">
              Tracks printed dates and renewal history separately from payroll readiness. Paper originals stay with the employer.
            </p>
          </div>
          {writableTypes.length > 0 && !adding && (
            <Button type="button" variant="outline" className="min-h-11" onClick={() => setAdding(true)}>
              Add credential
            </Button>
          )}
        </div>
      </CardHeader>
      <CardContent className="space-y-4">
        {data.turned_off_at && (
          <Alert tone="info">Credentials turned off on {inGuam.format(new Date(data.turned_off_at))}.</Alert>
        )}

        {adding && writableTypes.length > 0 && (
          <CredentialForm
            title="Record credential"
            audience={audience}
            companyId={companyId}
            employeeId={employeeId}
            guamToday={data.guam_today}
            types={writableTypes}
            documents={data.linkable_documents}
            onSaved={reload}
            onCancel={() => setAdding(false)}
          />
        )}

        {data.credentials.length === 0 ? (
          <p className="text-sm text-neutral-600">No credentials recorded yet for this employee.</p>
        ) : (
          <ul className="divide-y divide-neutral-200">
            {data.credentials.map(credential => (
              <CredentialRow
                key={credential.id}
                credential={credential}
                audience={audience}
                companyId={companyId}
                employeeId={employeeId}
                guamToday={data.guam_today}
                documents={data.linkable_documents}
                onSaved={reload}
              />
            ))}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}

function CredentialForm({
  title,
  audience,
  companyId,
  employeeId,
  guamToday,
  types,
  fixedTypeId,
  replacesCredentialId,
  documents,
  onSaved,
  onCancel,
}: {
  title: string;
  audience: 'staff' | 'client';
  companyId: number;
  employeeId: number;
  guamToday: string;
  types: CompanyCredentialTypeRecord[];
  fixedTypeId?: number;
  replacesCredentialId?: number;
  documents: LinkableDocumentOption[];
  onSaved: () => void;
  onCancel: () => void;
}) {
  const [saving, setSaving] = useState(false);
  const { notify } = useFeedback();
  const [error, setError] = useState('');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const typeId = fixedTypeId ?? Number(form.get('company_credential_type_id'));
    const docRaw = String(form.get('client_document_id') ?? '').trim();
    setSaving(true);
    setError('');
    try {
      await credentialsApi.createEmployeeCredential(audience, companyId, employeeId, {
        company_credential_type_id: typeId,
        issued_on: String(form.get('issued_on') ?? '').trim(),
        expires_on: String(form.get('expires_on') ?? '').trim() || null,
        identifier_last4: String(form.get('identifier_last4') ?? '').trim() || null,
        paper_location: String(form.get('paper_location') ?? '').trim() || null,
        client_document_id: docRaw ? Number(docRaw) : null,
        replaces_credential_id: replacesCredentialId ?? null,
        verify: form.get('verify') === 'on',
        note: String(form.get('note') ?? '').trim() || null,
      });
      notify({ tone: 'success', message: replacesCredentialId ? 'Credential renewed.' : 'Credential saved.' });
      onSaved();
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'The credential could not be saved.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <form
      onSubmit={event => void submit(event)}
      className="space-y-3 rounded-lg border border-neutral-200 p-3"
      aria-label={title}
    >
      <h3 className="font-medium text-neutral-950">{title}</h3>
      <fieldset disabled={saving} className="space-y-3">
        {!fixedTypeId && (
          <label className="block text-sm font-medium">
            Credential type
            <select
              name="company_credential_type_id"
              required
              className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base"
            >
              {types.map(type => (
                <option key={type.id} value={type.id}>{type.name}</option>
              ))}
            </select>
          </label>
        )}
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <Input type="date" name="issued_on" label="Printed issued date" defaultValue={guamToday} required />
          <Input type="date" name="expires_on" label="Printed expiration date (optional)" />
        </div>
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <Input
            name="identifier_last4"
            label="Certificate number last 4 (optional)"
            maxLength={4}
            placeholder="e.g., 4821"
          />
          <Input
            name="paper_location"
            label="Where the paper copy is kept"
            maxLength={500}
            placeholder="e.g., Kitchen health cert binder"
          />
        </div>
        {documents.length > 0 && (
          <label className="block text-sm font-medium">
            Link existing document (optional — no new upload)
            <select
              name="client_document_id"
              className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base"
            >
              <option value="">None linked</option>
              {documents.map(doc => (
                <option key={doc.id} value={doc.id}>{doc.title} ({doc.file_name})</option>
              ))}
            </select>
          </label>
        )}
        <label className="flex min-h-11 items-center gap-2 text-sm font-medium">
          <input type="checkbox" name="verify" className="h-4 w-4 rounded border-neutral-300" />
          Mark original certificate verified now
        </label>
        <label className="block text-sm font-medium">
          Note (optional)
          <textarea
            name="note"
            rows={2}
            maxLength={1000}
            className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
          />
        </label>
        {error && <ActionFeedback tone="error" message={error} />}
        <div className="flex flex-wrap gap-2">
          <Button type="submit" className="min-h-11">
            {saving ? 'Saving…' : replacesCredentialId ? 'Save renewal' : 'Save credential'}
          </Button>
          <Button type="button" variant="outline" className="min-h-11" onClick={onCancel}>
            Cancel
          </Button>
        </div>
      </fieldset>
    </form>
  );
}

function CredentialRow({ credential, audience, companyId, employeeId, guamToday, documents, onSaved }: {
  credential: EmployeeCredentialRecord;
  audience: 'staff' | 'client';
  companyId: number;
  employeeId: number;
  guamToday: string;
  documents: LinkableDocumentOption[];
  onSaved: () => void;
}) {
  const [mode, setMode] = useState<'none' | 'renew' | 'state'>('none');
  const { notify } = useFeedback();
  const [targetState, setTargetState] = useState<'waived' | 'inactive'>('inactive');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');

  const ownerLabel = credential.owner_party === 'cornerstone'
    ? 'Cornerstone'
    : audience === 'staff' ? 'Client' : 'You';

  async function verifyNow() {
    setSaving(true);
    setError('');
    try {
      await credentialsApi.updateEmployeeCredential(audience, companyId, employeeId, credential.id, { verify: true });
      notify({ tone: 'success', message: 'Credential verified.' });
      onSaved();
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'Could not verify credential.');
    } finally {
      setSaving(false);
    }
  }

  async function submitState(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    setSaving(true);
    setError('');
    try {
      await credentialsApi.updateEmployeeCredential(audience, companyId, employeeId, credential.id, {
        state: targetState,
        state_reason: String(form.get('state_reason') ?? '').trim(),
      });
      setMode('none');
      notify({ tone: 'success', message: 'Credential status updated.' });
      onSaved();
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'Could not update credential state.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <li className="min-w-0 space-y-2 py-3">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0 space-y-1 break-words">
          <div className="flex flex-wrap items-center gap-2">
            <h3 className="font-medium text-neutral-950">{credential.credential_type_name}</h3>
            <Badge variant={statusVariants[credential.derived_status]}>
              {statusLabels[credential.derived_status]}
            </Badge>
            {credential.identifier_last4 && (
              <span className="text-xs text-neutral-600">Ending in {credential.identifier_last4}</span>
            )}
          </div>
          <p className="text-sm text-neutral-700">
            {ownerLabel} · Issued {formatDate(credential.issued_on)}
            {credential.expires_on ? ` · Expires ${formatDate(credential.expires_on)}` : ' · No expiration date'}
            {credential.state === 'active' && credential.days_until_expiry !== null && (
              credential.days_until_expiry < 0
                ? ` (${Math.abs(credential.days_until_expiry)}d overdue)`
                : credential.days_until_expiry === 0
                  ? ' (expires today)'
                  : ` (${credential.days_until_expiry}d left)`
            )}
          </p>
          {credential.verified_at && (
            <p className="text-sm text-neutral-600">
              Verified {inGuam.format(new Date(credential.verified_at))}
              {credential.verified_by_name && ` by ${credential.verified_by_name}`}
            </p>
          )}
          {!credential.status_only && credential.paper_location && (
            <p className="text-sm text-neutral-600">Paper copy: {credential.paper_location}</p>
          )}
          {!credential.status_only && credential.client_document && (
            <p className="text-sm text-neutral-600">
              Linked document: {credential.client_document.title} ({credential.client_document.file_name})
            </p>
          )}
          {!credential.status_only && credential.state_reason && (
            <p className="text-sm text-neutral-600">Reason: {credential.state_reason}</p>
          )}
          {credential.replaces_credential_id && (
            <p className="text-xs text-neutral-500">Renewed from prior record #{credential.replaces_credential_id}</p>
          )}
          {!credential.status_only && credential.note && (
            <p className="whitespace-pre-line text-sm text-neutral-600">{credential.note}</p>
          )}
        </div>

        {credential.writable && mode === 'none' && (
          <div className="flex flex-wrap gap-2">
            {credential.state === 'active' && (
              <Button
                type="button"
                variant="outline"
                className="min-h-11"
                aria-label={`Renew ${credential.credential_type_name}`}
                onClick={() => setMode('renew')}
              >
                Renew
              </Button>
            )}
            {credential.state === 'active' && !credential.verified_at && (
              <Button
                type="button"
                variant="outline"
                className="min-h-11"
                disabled={saving}
                onClick={() => void verifyNow()}
              >
                Verify
              </Button>
            )}
            {credential.can_waive && credential.state === 'active' && (
              <Button
                type="button"
                variant="outline"
                className="min-h-11"
                onClick={() => { setTargetState('waived'); setMode('state'); }}
              >
                Waive
              </Button>
            )}
            <Button
              type="button"
              variant="outline"
              className="min-h-11"
              onClick={() => { setTargetState('inactive'); setMode('state'); }}
            >
              Mark inactive
            </Button>
          </div>
        )}
      </div>

      {error && mode === 'none' && <ActionFeedback tone="error" message={error} />}

      {credential.writable && mode === 'renew' && (
        <CredentialForm
          title={`Renew ${credential.credential_type_name}`}
          audience={audience}
          companyId={companyId}
          employeeId={employeeId}
          guamToday={guamToday}
          types={[]}
          fixedTypeId={credential.company_credential_type_id}
          replacesCredentialId={credential.id}
          documents={documents}
          onSaved={() => { setMode('none'); onSaved(); }}
          onCancel={() => setMode('none')}
        />
      )}

      {credential.writable && mode === 'state' && (
        <form
          onSubmit={event => void submitState(event)}
          className="space-y-3 rounded-lg border border-neutral-200 p-3"
          aria-label={`${targetState === 'waived' ? 'Waive' : 'Mark inactive'} ${credential.credential_type_name}`}
        >
          <fieldset disabled={saving} className="space-y-3">
            <Input
              name="state_reason"
              label={targetState === 'waived' ? 'Waiver reason' : 'Reason for marking inactive'}
              required
              maxLength={500}
            />
            {error && <ActionFeedback tone="error" message={error} />}
            <div className="flex flex-wrap gap-2">
              <Button type="submit" className="min-h-11">
                {saving ? 'Saving…' : targetState === 'waived' ? 'Confirm waiver' : 'Confirm inactive'}
              </Button>
              <Button
                type="button"
                variant="outline"
                className="min-h-11"
                onClick={() => { setMode('none'); setError(''); }}
              >
                Cancel
              </Button>
            </div>
          </fieldset>
        </form>
      )}
    </li>
  );
}
