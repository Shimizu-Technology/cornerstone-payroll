import { useEffect, useState, type FormEvent } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Link, useParams } from 'react-router';
import { companyModulesPath } from '@/lib/routes';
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
  policiesApi,
  type AudienceRule,
  type CompanyPoliciesResponse,
  type CompanyPolicyDetailResponse,
  type CompanyPolicyRecord,
  type HrOwnerParty,
} from '@/services/hr-policies-credentials';

const inGuam = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', dateStyle: 'medium' });
export const UNSAVED_POLICY_MESSAGE = 'You have unsaved policy changes. Leave without saving?';

function audienceLabel(rule: AudienceRule): string {
  switch (rule.scope) {
    case 'all_active':
      return 'All active employees';
    case 'employment_types':
      return `Employment types: ${(rule.employment_types ?? []).join(', ')}`;
    case 'departments':
      return `Departments (${(rule.department_ids ?? []).length} selected)`;
    case 'job_roles':
      return `Job roles (${(rule.company_job_role_ids ?? []).length} selected)`;
    default:
      return 'Assigned employees';
  }
}

export function CompanyPolicies() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const audience: 'staff' | 'client' = isClient ? 'client' : 'staff';

  const [data, setData] = useState<CompanyPoliciesResponse | null>();
  const [error, setError] = useState('');
  // Results go straight to the toast, so a repeated identical save confirms again.
  const { notify } = useFeedback();
  const [attempt, setAttempt] = useState(0);
  const [creating, setCreating] = useState(false);
  const [publishingFor, setPublishingFor] = useState<number>();
  const [selectedReport, setSelectedReport] = useState<{ policyId: number; versionId?: number }>();
  const [report, setReport] = useState<CompanyPolicyDetailResponse>();
  const [reportError, setReportError] = useState('');

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    void policiesApi.list(audience, companyId, controller.signal)
      .then(result => {
        if (!controller.signal.aborted) {
          setData(Array.isArray(result?.policies) ? result : null);
        }
      })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (problem instanceof ApiError && (problem.status === 403 || problem.status === 404)) {
          setData(null);
        } else {
          setError(problem instanceof Error ? problem.message : 'Policies could not be loaded.');
        }
      });
    return () => controller.abort();
  }, [audience, companyId, attempt]);

  useEffect(() => {
    if (!selectedReport || !Number.isFinite(companyId)) return;
    const controller = new AbortController();
    void policiesApi.show(audience, companyId, selectedReport.policyId, selectedReport.versionId, controller.signal)
      .then(result => {
        if (!controller.signal.aborted) {
          setReport(result);
          setReportError('');
        }
      })
      .catch((problem: unknown) => {
        if (!controller.signal.aborted) {
          setReportError(problem instanceof Error ? problem.message : 'Compliance report could not be loaded.');
        }
      });
    return () => controller.abort();
  }, [audience, companyId, selectedReport, attempt]);

  function reload(message?: string) {
    setError('');
    if (message) notify({ tone: 'success', message });
    setCreating(false);
    setPublishingFor(undefined);
    setAttempt(value => value + 1);
  }

  async function archivePolicy(policy: CompanyPolicyRecord) {
    try {
      await policiesApi.update(companyId, policy.id, { status: 'archived' });
      reload(`Archived ${policy.title}.`);
    } catch (problem) {
      notify({ tone: 'error', message: problem instanceof Error ? problem.message : 'Policy could not be archived.' });
    }
  }

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Company policies"
        description="Published company policies and paper acknowledgment tracking. Signed paper copies stay with the employer."
      />

      <div className="mx-auto max-w-5xl space-y-4 px-4 pb-8 sm:px-6">
        {error && <Alert role="alert" tone="error">{error}</Alert>}

        {data === undefined && !error && (
          <p role="status" className="text-sm text-neutral-600">Loading policies…</p>
        )}

        {data === null && !error && (
          <Card>
            <CardContent className="py-6">
              <p className="text-sm text-neutral-700">
                Policies are currently turned off for this client.
              </p>
              {!isClient && (
                <Link
                  to={companyModulesPath(companyId)}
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
                <strong>Policies are not active yet.</strong> You can set up policies before turning this module on. No employee acknowledgment tasks or notifications are created until Policies is turned on.
                {!isClient && (
                  <>
                    {' '}
                    <Link to={companyModulesPath(companyId)} className="font-medium underline">
                      Open client modules
                    </Link>
                  </>
                )}
              </Alert>
            )}
            {data.turned_off_at && (
              <Alert tone="info">
                Policies turned off on {inGuam.format(new Date(data.turned_off_at))}. Historical records remain read-only.
              </Alert>
            )}

            <div className="flex flex-wrap items-center justify-between gap-3">
              <div className="flex flex-wrap items-center gap-2">
                <p className="text-sm text-neutral-600">
                  {data.policies.length} {data.policies.length === 1 ? 'policy' : 'policies'} recorded · Archive only, never deleted.
                </p>
                {!data.active && !data.turned_off_at && <Badge variant="outline">Not active yet</Badge>}
              </div>
              {data.can_manage && !creating && (
                <Button type="button" className="min-h-11" onClick={() => setCreating(true)}>
                  Add policy
                </Button>
              )}
            </div>

            {data.can_manage && creating && (
              <CreatePolicyForm
                companyId={companyId}
                active={data.active}
                guamToday={data.guam_today}
                onSaved={title => reload(data.active ? `Published ${title}.` : `Saved ${title} (not active yet).`)}
                onCancel={() => setCreating(false)}
              />
            )}

            {data.policies.length === 0 ? (
              <Card>
                <CardContent className="py-6 text-sm text-neutral-600">
                  {!data.active && !data.turned_off_at
                    ? 'No policies set up yet for this client.'
                    : 'No policies published yet for this client.'}
                </CardContent>
              </Card>
            ) : (
              <div className="space-y-4">
                {data.policies.map(policy => {
                  const latest = policy.latest_version;
                  const ownerLabel = policy.owner_party === 'cornerstone'
                    ? 'Cornerstone'
                    : isClient ? 'You' : 'Client';
                  return (
                    <Card key={policy.id}>
                      <CardHeader>
                        <div className="flex flex-wrap items-start justify-between gap-3">
                          <div className="min-w-0 max-w-full space-y-1 [overflow-wrap:anywhere]">
                            <div className="flex flex-wrap items-center gap-2">
                              <CardTitle className="[overflow-wrap:anywhere]">{policy.title}</CardTitle>
                              {latest && <Badge variant="outline">{latest.version_label}</Badge>}
                              <Badge variant={policy.status === 'active' ? 'success' : 'outline'}>
                                {policy.status === 'active' ? 'Active' : 'Archived'}
                              </Badge>
                            </div>
                            <p className="text-sm text-neutral-600">
                              Owner: {ownerLabel} · Audience: {audienceLabel(policy.audience_rule)} · Due {policy.ack_due_days} days from publication
                            </p>
                          </div>
                          <div className="flex flex-wrap gap-2">
                            <Button
                              type="button"
                              variant="outline"
                              className="min-h-11"
                              onClick={() => setSelectedReport({ policyId: policy.id, versionId: latest?.id })}
                            >
                              Compliance report
                            </Button>
                            {data.can_manage && policy.status === 'active' && (
                              <>
                                {data.active && (
                                  <Button
                                    type="button"
                                    variant="outline"
                                    className="min-h-11"
                                    onClick={() => setPublishingFor(publishingFor === policy.id ? undefined : policy.id)}
                                  >
                                    Publish new version
                                  </Button>
                                )}
                                <Button
                                  type="button"
                                  variant="outline"
                                  className="min-h-11"
                                  onClick={() => void archivePolicy(policy)}
                                >
                                  Archive
                                </Button>
                              </>
                            )}
                          </div>
                        </div>
                      </CardHeader>
                      <CardContent className="space-y-3">
                        {latest && (
                          <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm">
                            <p className="font-medium text-neutral-900">
                              Current version: {latest.version_label} · Effective {formatDate(latest.effective_on)}
                            </p>
                            {latest.summary && <p className="mt-1 text-neutral-700">{latest.summary}</p>}
                            {(latest.master_copy_location || latest.covered_count !== undefined) && (
                              <p className="mt-1 text-neutral-600">
                                {latest.master_copy_location && <>Master copy: {latest.master_copy_location}</>}
                                {latest.master_copy_location && latest.covered_count !== undefined && ' · '}
                                {latest.covered_count !== undefined && (
                                  <>{latest.acknowledged_count ?? 0} of {latest.covered_count} acknowledged</>
                                )}
                              </p>
                            )}
                          </div>
                        )}

                        {data.can_manage && publishingFor === policy.id && (
                          <PublishVersionForm
                            companyId={companyId}
                            policy={policy}
                            guamToday={data.guam_today}
                            onSaved={label => reload(`Published ${label} for ${policy.title}.`)}
                            onCancel={() => setPublishingFor(undefined)}
                          />
                        )}

                        {policy.versions.length > 1 && (
                          <details className="text-sm text-neutral-700">
                            <summary className="min-h-9 cursor-pointer py-1 font-medium">
                              Version history ({policy.versions.length})
                            </summary>
                            <ul className="space-y-1 pl-4">
                              {policy.versions.map(version => (
                                <li key={version.id} className="flex flex-wrap items-center gap-2">
                                  <span>
                                    <strong>{version.version_label}</strong> · Effective {formatDate(version.effective_on)} · {version.acknowledged_count ?? 0} acknowledged
                                  </span>
                                  <button
                                    type="button"
                                    className="text-primary-700 underline"
                                    onClick={() => setSelectedReport({ policyId: policy.id, versionId: version.id })}
                                  >
                                    View report
                                  </button>
                                </li>
                              ))}
                            </ul>
                          </details>
                        )}
                      </CardContent>
                    </Card>
                  );
                })}
              </div>
            )}

            {selectedReport && (
              <Card>
                <CardHeader>
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <CardTitle>
                      Compliance report{report ? ` — ${report.policy.title}` : ''}
                    </CardTitle>
                    <Button type="button" variant="outline" className="min-h-11" onClick={() => { setSelectedReport(undefined); setReport(undefined); }}>
                      Close report
                    </Button>
                  </div>
                </CardHeader>
                <CardContent className="space-y-3">
                  {reportError && <Alert role="alert" tone="error">{reportError}</Alert>}
                  {report && (
                    <>
                      <div className="flex flex-wrap items-center gap-2">
                        <label className="text-sm font-medium">
                          Version
                          <select
                            className="ml-2 min-h-11 rounded-md border border-neutral-300 bg-white px-3 text-base"
                            value={report.selected_version_id ?? ''}
                            onChange={event => setSelectedReport({
                              policyId: report.policy.id,
                              versionId: Number(event.target.value),
                            })}
                          >
                            {report.policy.versions.map(version => (
                              <option key={version.id} value={version.id}>
                                {version.version_label} (effective {formatDate(version.effective_on)})
                              </option>
                            ))}
                          </select>
                        </label>
                      </div>
                      {report.acknowledgments_report.length === 0 ? (
                        <p className="text-sm text-neutral-600">No employees in this policy&apos;s audience.</p>
                      ) : (
                        <ul className="divide-y divide-neutral-200">
                          {report.acknowledgments_report.map(row => (
                            <li key={row.employee_id} className="flex flex-wrap items-center justify-between gap-2 py-2 text-sm">
                              <div className="min-w-0 break-words">
                                <Link
                                  to={`/companies/${companyId}/employees/${row.employee_id}`}
                                  className="font-medium text-primary-700 underline"
                                >
                                  {row.employee_name}
                                </Link>
                                {row.acknowledged_on && (
                                  <span className="ml-2 text-neutral-600">
                                    Signed {formatDate(row.acknowledged_on)}
                                    {!report.status_only && row.paper_location && ` · ${row.paper_location}`}
                                  </span>
                                )}
                              </div>
                              <Badge variant={row.status === 'acknowledged' ? 'success' : 'warning'}>
                                {row.status === 'acknowledged' ? 'Acknowledged' : 'Pending'}
                              </Badge>
                            </li>
                          ))}
                        </ul>
                      )}
                    </>
                  )}
                </CardContent>
              </Card>
            )}
          </>
        )}
      </div>
    </div>
  );
}

function isNewPolicyFormDirty(form: HTMLFormElement, guamToday: string): boolean {
  const data = new FormData(form);
  return String(data.get('title') ?? '').trim() !== ''
    || String(data.get('owner_party') ?? 'client') !== 'client'
    || String(data.get('audience_scope') ?? 'all_active') !== 'all_active'
    || String(data.get('ack_due_days') ?? '14') !== '14'
    || String(data.get('version_label') ?? 'v1').trim() !== 'v1'
    || String(data.get('effective_on') ?? guamToday) !== guamToday
    || String(data.get('master_copy_location') ?? '').trim() !== ''
    || String(data.get('summary') ?? '').trim() !== '';
}

function isPublishVersionFormDirty(
  form: HTMLFormElement,
  policy: CompanyPolicyRecord,
  guamToday: string,
  defaultLabel: string,
): boolean {
  const data = new FormData(form);
  const defaultLocation = policy.latest_version?.master_copy_location ?? '';
  return String(data.get('version_label') ?? defaultLabel).trim() !== defaultLabel
    || String(data.get('effective_on') ?? guamToday) !== guamToday
    || String(data.get('master_copy_location') ?? defaultLocation) !== defaultLocation
    || String(data.get('summary') ?? '').trim() !== ''
    || data.get('requires_reacknowledgment') !== 'on';
}

function CreatePolicyForm({ companyId, active, guamToday, onSaved, onCancel }: {
  companyId: number;
  active: boolean;
  guamToday: string;
  onSaved: (title: string) => void;
  onCancel: () => void;
}) {
  const [saving, setSaving] = useState(false);
  const [dirty, setDirty] = useState(false);
  const [error, setError] = useState('');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const title = String(form.get('title') ?? '').trim();
    const ownerParty = String(form.get('owner_party') ?? 'client') as HrOwnerParty;
    const scope = String(form.get('audience_scope') ?? 'all_active');
    const audienceRule: AudienceRule = scope === 'hourly_only'
      ? { scope: 'employment_types', employment_types: ['hourly'] }
      : scope === 'salary_only'
        ? { scope: 'employment_types', employment_types: ['salary'] }
        : { scope: 'all_active' };

    setSaving(true);
    setError('');
    try {
      await policiesApi.create(companyId, {
        title,
        owner_party: ownerParty,
        audience_rule: audienceRule,
        ack_due_days: Number(form.get('ack_due_days') ?? 14),
        version_label: String(form.get('version_label') ?? 'v1').trim(),
        effective_on: String(form.get('effective_on') ?? guamToday).trim(),
        summary: String(form.get('summary') ?? '').trim(),
        master_copy_location: String(form.get('master_copy_location') ?? '').trim(),
      });
      setDirty(false);
      onSaved(title);
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'Policy could not be created.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{active ? 'New policy (publishes immutable v1)' : 'New policy (setup — not active yet)'}</CardTitle>
      </CardHeader>
      <CardContent>
        <form
          onChange={event => setDirty(isNewPolicyFormDirty(event.currentTarget, guamToday))}
          onSubmit={event => void submit(event)}
          className="space-y-3"
          aria-label="New policy"
        >
          <UnsavedPayrollChangesGuard dirty={dirty} message={UNSAVED_POLICY_MESSAGE} />
          <fieldset disabled={saving} className="space-y-3">
            <Input name="title" label="Policy title" placeholder="e.g., Employee Handbook" required maxLength={200} />
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
              <label className="block text-sm font-medium">
                Owner
                <select name="owner_party" defaultValue="client" className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
                  <option value="client">Client</option>
                  <option value="cornerstone">Cornerstone</option>
                </select>
              </label>
              <label className="block text-sm font-medium">
                Audience
                <select name="audience_scope" defaultValue="all_active" className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3 text-base">
                  <option value="all_active">All active employees</option>
                  <option value="hourly_only">Hourly employees</option>
                  <option value="salary_only">Salaried employees</option>
                </select>
              </label>
              <Input type="number" name="ack_due_days" label="Sign-off due (days)" defaultValue="14" min={0} max={365} required />
            </div>
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <Input name="version_label" label="Initial version label" defaultValue="v1" required maxLength={80} />
              <Input type="date" name="effective_on" label="Effective date" defaultValue={guamToday} required />
            </div>
            <Input
              name="master_copy_location"
              label="Where the master policy copy is kept"
              placeholder="e.g., Manager office HR binder, tab 1"
              required
              maxLength={500}
            />
            <label className="block text-sm font-medium">
              Summary
              <textarea
                name="summary"
                rows={2}
                required
                maxLength={2000}
                className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
              />
            </label>
            {error && <Alert role="alert" tone="error">{error}</Alert>}
            <div className="flex flex-wrap gap-2">
              <Button type="submit" className="min-h-11">
                {saving ? (active ? 'Publishing…' : 'Saving…') : (active ? 'Publish policy' : 'Save policy')}
              </Button>
              <Button type="button" variant="outline" className="min-h-11" onClick={onCancel}>Cancel</Button>
            </div>
          </fieldset>
        </form>
      </CardContent>
    </Card>
  );
}

function PublishVersionForm({ companyId, policy, guamToday, onSaved, onCancel }: {
  companyId: number;
  policy: CompanyPolicyRecord;
  guamToday: string;
  onSaved: (label: string) => void;
  onCancel: () => void;
}) {
  const [saving, setSaving] = useState(false);
  const [dirty, setDirty] = useState(false);
  const [error, setError] = useState('');
  const nextNumber = (policy.latest_version?.version_number ?? 0) + 1;
  const defaultLabel = `v${nextNumber}`;

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const label = String(form.get('version_label') ?? '').trim();
    setSaving(true);
    setError('');
    try {
      await policiesApi.publishVersion(companyId, policy.id, {
        version_label: label,
        effective_on: String(form.get('effective_on') ?? guamToday).trim(),
        summary: String(form.get('summary') ?? '').trim(),
        master_copy_location: String(form.get('master_copy_location') ?? '').trim(),
        requires_reacknowledgment: form.get('requires_reacknowledgment') === 'on',
      });
      setDirty(false);
      onSaved(label);
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'Version could not be published.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <form
      onChange={event => setDirty(isPublishVersionFormDirty(event.currentTarget, policy, guamToday, defaultLabel))}
      onSubmit={event => void submit(event)}
      className="space-y-3 rounded-lg border border-neutral-200 p-3"
      aria-label={`Publish new version for ${policy.title}`}
    >
      <UnsavedPayrollChangesGuard dirty={dirty} message={UNSAVED_POLICY_MESSAGE} />
      <h4 className="font-medium text-neutral-950">Publish new immutable version</h4>
      <fieldset disabled={saving} className="space-y-3">
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <Input name="version_label" label="Version label" defaultValue={defaultLabel} required maxLength={80} />
          <Input type="date" name="effective_on" label="Effective date" defaultValue={guamToday} required />
        </div>
        <Input
          name="master_copy_location"
          label="Where the master policy copy is kept"
          defaultValue={policy.latest_version?.master_copy_location ?? ''}
          required
          maxLength={500}
        />
        <label className="block text-sm font-medium">
          Summary of changes
          <textarea
            name="summary"
            rows={2}
            required
            maxLength={2000}
            className="mt-1 block w-full rounded-md border border-neutral-300 bg-white p-2 text-base"
          />
        </label>
        <label className="flex min-h-11 items-center gap-2 text-sm font-medium">
          <input type="checkbox" name="requires_reacknowledgment" defaultChecked className="h-4 w-4 rounded border-neutral-300" />
          Require employees in audience to sign this new version on paper
        </label>
        {error && <Alert role="alert" tone="error">{error}</Alert>}
        <div className="flex flex-wrap gap-2">
          <Button type="submit" className="min-h-11">{saving ? 'Publishing…' : 'Publish version'}</Button>
          <Button type="button" variant="outline" className="min-h-11" onClick={onCancel}>Cancel</Button>
        </div>
      </fieldset>
    </form>
  );
}
