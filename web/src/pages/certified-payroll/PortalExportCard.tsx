import { useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  certifiedPayrollApi,
  type PortalClassificationMapping,
  type PortalMappingInput,
  type PortalMappingRecord,
  type PortalMappingsResponse,
} from '@/services/certified-payroll';

/** The Guam calendar day of an ISO-8601 instant, as YYYY-MM-DD. */
function guamDay(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso.slice(0, 10);
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'Pacific/Guam', year: 'numeric', month: '2-digit', day: '2-digit' }).format(date);
}

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

/**
 * A project's portal export settings (CP-2.2): the codes the prime contractor's
 * portal expects, the classification and deduction code maps, how many rows a
 * file may hold, and the personal-details opt-in. Shown only while the
 * payroll.certified_payroll.portal_exports switch is on.
 */
export function PortalExportCard({ companyId, projectId, canEdit, onSaved }: {
  companyId: number;
  projectId: number;
  /** Client configuration access and the project isn't archived. */
  canEdit: boolean;
  onSaved: (done: string) => void;
}): ReactElement {
  const [data, setData] = useState<PortalMappingsResponse | null>(null);
  const [error, setError] = useState('');
  const [editing, setEditing] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [conflict, setConflict] = useState('');

  useEffect(() => {
    const controller = new AbortController();
    certifiedPayrollApi.listPortalMappings(companyId, projectId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => { if (!controller.signal.aborted) setError(message(problem, 'The export settings could not be loaded.')); });
    return () => controller.abort();
  }, [companyId, projectId, attempt]);

  const mapping = data?.mappings.find((row) => row.portal_type === 'custom_csv') ?? null;
  const unavailable = data?.options.portals.filter((portal) => !portal.available) ?? [];
  const canManage = canEdit && Boolean(data?.can_manage);

  return (
    <Card>
      <CardHeader>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <CardTitle>Portal export</CardTitle>
          {canManage && !editing && (
            <Button type="button" variant={mapping ? 'outline' : 'primary'} className="min-h-11" onClick={() => { setConflict(''); setEditing(true); }}>
              {mapping ? 'Edit export settings' : 'Set up Custom CSV export'}
            </Button>
          )}
        </div>
        <p className="text-sm text-neutral-600">
          Export each weekly report as a file to upload to the prime contractor’s portal. The file uses the report’s saved figures,
          exactly as they print on the WH-347.
        </p>
      </CardHeader>
      <CardContent className="space-y-4">
        {error && <Alert tone="error">{error}</Alert>}
        {conflict && <Alert tone="warning">{conflict}</Alert>}
        {!data && !error && <p role="status" className="text-sm text-neutral-600">Loading export settings…</p>}
        {data && editing && canManage && (
          <PortalMappingForm key={mapping?.lock_version ?? 'new'} companyId={companyId} projectId={projectId} data={data} mapping={mapping}
            onCancel={() => setEditing(false)}
            onSaved={(done) => { setEditing(false); setAttempt((value) => value + 1); onSaved(done); }}
            onStale={(text) => { setEditing(false); setConflict(text); setAttempt((value) => value + 1); }} />
        )}
        {data && !editing && (mapping ? <MappingSummary mapping={mapping} data={data} /> : (
          <p className="text-sm text-neutral-600">Not set up yet. Reports can still be downloaded as the WH-347 PDF.</p>
        ))}
        {data && unavailable.length > 0 && (
          <ul className="space-y-1 text-sm text-neutral-600">
            {unavailable.map((portal) => (
              <li key={portal.portal_type}><span className="font-medium text-neutral-800">{portal.label}:</span> {portal.unavailable_reason}</li>
            ))}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}

function MappingSummary({ mapping, data }: { mapping: PortalMappingRecord; data: PortalMappingsResponse }): ReactElement {
  const mappedClassifications = Object.keys(mapping.classification_mappings).length;
  const mappedDeductions = Object.keys(mapping.deduction_mappings).length;
  return (
    <div className="space-y-3">
      <dl className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
        <Fact label="Format" value="Custom CSV (version 1)" />
        <Fact label="Portal project code" value={mapping.portal_project_code} />
        <Fact label="Portal contractor ID" value={mapping.portal_contractor_id} />
        <Fact label="Rows per file" value={`${mapping.max_rows_per_file}. A bigger week is split into several files.`} />
        <Fact label="Classifications mapped" value={`${mappedClassifications} of ${data.options.classifications.length}`} />
        <Fact label="Deductions mapped" value={String(mappedDeductions)} />
      </dl>
      {mapping.include_pii ? (
        <Alert tone="warning">
          Exports include each worker’s full SSN, address, phone and email.
          {mapping.pii_opted_in_by_name && ` Turned on by ${mapping.pii_opted_in_by_name}`}
          {mapping.pii_opted_in_at && ` on ${formatDate(guamDay(mapping.pii_opted_in_at))}`}.
        </Alert>
      ) : (
        <p className="text-sm text-neutral-600">
          <Badge variant="outline">Personal details left out</Badge>{' '}
          Workers are identified by the last four SSN digits or a worker ID, as on the WH-347.
        </p>
      )}
    </div>
  );
}

function Fact({ label, value }: { label: string; value: string | null | undefined }): ReactElement {
  return (
    <div className="min-w-0 [overflow-wrap:anywhere]">
      <dt className="text-xs font-medium text-neutral-600">{label}</dt>
      <dd className="text-sm text-neutral-950">{value || '—'}</dd>
    </div>
  );
}

function PortalMappingForm({ companyId, projectId, data, mapping, onCancel, onSaved, onStale }: {
  companyId: number;
  projectId: number;
  data: PortalMappingsResponse;
  mapping: PortalMappingRecord | null;
  onCancel: () => void;
  onSaved: (done: string) => void;
  /** Someone else saved first: leave the form and show why, with the settings reloaded. */
  onStale: (text: string) => void;
}): ReactElement {
  const { options } = data;
  const [projectCode, setProjectCode] = useState(mapping?.portal_project_code ?? '');
  const [contractorId, setContractorId] = useState(mapping?.portal_contractor_id ?? '');
  const [maxRows, setMaxRows] = useState(String(mapping?.max_rows_per_file ?? options.default_max_rows_per_file));
  const [classifications, setClassifications] = useState<Record<string, PortalClassificationMapping>>(mapping?.classification_mappings ?? {});
  const [deductions, setDeductions] = useState<Record<string, string>>(mapping?.deduction_mappings ?? {});
  const [includePii, setIncludePii] = useState(mapping?.include_pii ?? false);
  const [acknowledged, setAcknowledged] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const piiAllowed = options.portals.find((portal) => portal.portal_type === 'custom_csv')?.pii_opt_in ?? false;
  const turningOnPii = includePii && !mapping?.include_pii;
  const deductionLabels = Array.from(new Set([...options.deduction_labels, ...Object.keys(deductions)])).sort();

  function setClassification(id: number, field: keyof PortalClassificationMapping, value: string): void {
    setClassifications((current) => {
      const existing = current[String(id)] ?? { portal_craft: '' };
      return { ...current, [String(id)]: { ...existing, [field]: value } };
    });
  }

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (turningOnPii && !acknowledged) {
      setError('Confirm the privacy notice to include personal details in this export.');
      return;
    }
    setSaving(true);
    setError('');
    const payload: PortalMappingInput = {
      portal_project_code: projectCode, portal_contractor_id: contractorId, max_rows_per_file: Number(maxRows),
      classification_mappings: classifications, deduction_mappings: deductions, include_pii: includePii,
      ...(turningOnPii ? { pii_acknowledged: true } : {}),
    };
    try {
      if (mapping) {
        await certifiedPayrollApi.updatePortalMapping(companyId, projectId, mapping.id, { ...payload, lock_version: mapping.lock_version });
      } else {
        await certifiedPayrollApi.createPortalMapping(companyId, projectId, { ...payload, portal_type: 'custom_csv' });
      }
      onSaved('Saved the export settings.');
    } catch (problem) {
      const text = message(problem, 'The export settings could not be saved.');
      if (problem instanceof ApiError && problem.status === 409) {
        onStale(`${text} Your changes were not saved; the latest settings are shown below.`);
        return;
      }
      setError(text);
      setSaving(false);
    }
  }

  return (
    <form onSubmit={(event) => void submit(event)} className="space-y-5 rounded-xl border border-neutral-200 bg-neutral-50 p-4" aria-label="Custom CSV export settings">
      {error && <Alert tone="error">{error}</Alert>}
      <div className="grid gap-3 sm:grid-cols-3">
        <Input label="Portal project code" value={projectCode} maxLength={100} onChange={(event) => setProjectCode(event.target.value)}
          helperText="The project number the portal uses, if different from yours." />
        <Input label="Portal contractor ID" value={contractorId} maxLength={100} onChange={(event) => setContractorId(event.target.value)}
          helperText="Your company’s ID in the portal." />
        <Input label="Rows per file" type="number" required min={1} max={options.max_rows_per_file_limit} step={1} value={maxRows}
          onChange={(event) => setMaxRows(event.target.value)}
          helperText="A week with more rows is split into several files. Each file repeats the header row." />
      </div>

      <fieldset className="space-y-2">
        <legend className="text-sm font-semibold text-neutral-950">Classification codes</legend>
        <p className="text-sm text-neutral-600">Enter the craft (and classification, if the portal has one) the portal uses for each of your classifications. A report with an unmapped classification can’t be exported.</p>
        {options.classifications.length === 0 ? (
          <p className="text-sm text-neutral-600">No classifications are set up yet.</p>
        ) : (
          <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
            {options.classifications.map((row) => (
              <li key={row.id} className="grid gap-2 p-3 sm:grid-cols-[minmax(0,1fr)_minmax(0,1fr)_minmax(0,1fr)] sm:items-end">
                <p className="min-w-0 text-sm [overflow-wrap:anywhere]">
                  <span className="font-medium text-neutral-950">{row.code}</span> <span className="text-neutral-600">{row.name}</span>
                </p>
                <Input label="Portal craft" aria-label={`Portal craft for ${row.code}`} maxLength={100}
                  value={classifications[String(row.id)]?.portal_craft ?? ''} onChange={(event) => setClassification(row.id, 'portal_craft', event.target.value)} />
                <Input label="Portal classification (optional)" aria-label={`Portal classification for ${row.code}`} maxLength={100}
                  value={classifications[String(row.id)]?.portal_classification ?? ''}
                  onChange={(event) => setClassification(row.id, 'portal_classification', event.target.value)} />
              </li>
            ))}
          </ul>
        )}
      </fieldset>

      <fieldset className="space-y-2">
        <legend className="text-sm font-semibold text-neutral-950">Deduction codes</legend>
        <p className="text-sm text-neutral-600">The portal code for each deduction that prints under “Other” on the WH-347. Only deductions on a report need a code.</p>
        <ul className="grid gap-3 sm:grid-cols-2">
          {deductionLabels.map((label) => (
            <li key={label}>
              <Input label={label} aria-label={`Portal code for ${label}`} maxLength={100} value={deductions[label] ?? ''}
                onChange={(event) => setDeductions((current) => ({ ...current, [label]: event.target.value }))} />
            </li>
          ))}
        </ul>
      </fieldset>

      {piiAllowed && (
        <fieldset className="space-y-2">
          <legend className="text-sm font-semibold text-neutral-950">Personal details</legend>
          <label className="flex min-h-11 items-start gap-3 text-sm text-neutral-900">
            <input type="checkbox" className="mt-1 h-4 w-4" checked={includePii} disabled={!data.can_include_pii && !includePii}
              onChange={(event) => { setIncludePii(event.target.checked); setAcknowledged(false); }} />
            <span>
              <span className="font-medium">Include each worker’s full SSN, address, phone and email</span>
              <span className="block text-neutral-600">
                Off by default. Turn on only when the prime contractor requires these details in its portal.
                {!data.can_include_pii && ' Only an admin can turn this on.'}
              </span>
            </span>
          </label>
          {turningOnPii && (
            <Alert tone="warning">
              <p className="font-medium">Privacy notice</p>
              <p>
                Files exported from this project will carry full Social Security numbers and home contact details. Agencies receive the WH-347
                with the last four digits only (29 CFR 5.5(a)(3)(ii)(B)). Upload these files only to the prime contractor’s secure portal,
                don’t email them, and delete downloaded copies once uploaded. Every export is logged.
              </p>
              <label className="mt-2 flex min-h-11 items-start gap-3 text-sm">
                <input type="checkbox" className="mt-1 h-4 w-4" checked={acknowledged} onChange={(event) => setAcknowledged(event.target.checked)} />
                <span>I understand, and this portal needs these details.</span>
              </label>
            </Alert>
          )}
        </fieldset>
      )}

      <div className="flex flex-wrap gap-2">
        <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Saving…' : 'Save export settings'}</Button>
        <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={saving}>Cancel</Button>
      </div>
    </form>
  );
}
