import { useEffect, useState, type FormEvent } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { useAuth } from '@/contexts/AuthContext';
import { formatDate } from '@/lib/display-date';
import {
  certifiedPayrollApi,
  isCertifiedPayrollOff,
  type CertifiedPayrollOptions,
  type CertifiedPayrollProjectInput,
  type CertifiedPayrollProjectRecord,
  type CertifiedPayrollProjectResponse,
  type CertifiedPayrollRegime,
  type CertifiedPayrollRegimeKey,
} from '@/services/certified-payroll';
import { ProjectForm } from './ProjectForm';
import { WageDeterminationsCard } from './WageDeterminationsCard';
import { PortalExportCard } from './PortalExportCard';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';
import { boolLabel, contractorRoleLabels, excessCashLabels, projectStatusLabels, projectStatusVariants, submissionChannelLabels, weightedOtFloorLabels } from './labels';

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

export function CertifiedPayrollProject() {
  const { companyId: rawCompanyId, projectId: rawProjectId } = useParams();
  const companyId = Number(rawCompanyId);
  const projectId = Number(rawProjectId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();

  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CertifiedPayrollProjectResponse | null | undefined>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState(false);
  const [statusBusy, setStatusBusy] = useState(false);

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0 || !Number.isFinite(projectId) || projectId <= 0) return;
    const controller = new AbortController();
    certifiedPayrollApi.getProject(companyId, projectId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (isCertifiedPayrollOff(problem)) setData(null);
        else setError(message(problem, 'The project could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, projectId, attempt]);

  function reload(done?: string) {
    if (done) notify({ tone: 'success', message: done });
    setAttempt((value) => value + 1);
  }

  async function save(payload: CertifiedPayrollProjectInput) {
    await certifiedPayrollApi.updateProject(companyId, projectId, payload);
    setEditing(false);
    reload('Saved the project.');
  }

  async function setStatus(status: 'active' | 'completed' | 'archived', done: string) {
    if (statusBusy) return;
    setStatusBusy(true);
    try {
      await certifiedPayrollApi.updateProject(companyId, projectId, { status });
      reload(done);
    } catch (problem) {
      notify({ tone: 'error', message: message(problem, 'The project could not be changed.') });
    } finally {
      setStatusBusy(false);
    }
  }

  const project = data?.project;
  const archived = project?.status === 'archived';

  return (
    <div className="min-w-0 space-y-6">
      <Header title={project ? project.name : 'Certified payroll project'} description={project ? `Project ${project.code}` : undefined} />
      <div className="mx-auto max-w-5xl space-y-4 px-4 pb-8 sm:px-6">
        <Link to={`/companies/${companyId}/certified-payroll/projects`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
          Back to projects
        </Link>
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading project…</p>}
        {data === null && <CertifiedPayrollOffState companyId={companyId} canOpenModules={!isClient} />}

        {data && project && (
          <>
            {archived && (
              <Alert tone="info">
                This project is archived and can’t be edited. Restore it to make changes.
              </Alert>
            )}

            <Card>
              <CardHeader>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex flex-wrap items-center gap-2">
                    <CardTitle>Project details</CardTitle>
                    <Badge variant={projectStatusVariants[project.status]}>{projectStatusLabels[project.status]}</Badge>
                  </div>
                  {data.can_manage && (
                    <div className="flex flex-wrap gap-2">
                      {!archived && !editing && (
                        <Button type="button" variant="outline" className="min-h-11" onClick={() => setEditing(true)}>Edit details</Button>
                      )}
                      {project.status === 'active' && (
                        <Button type="button" variant="outline" className="min-h-11" disabled={statusBusy}
                          onClick={() => void setStatus('completed', 'Marked the project completed.')}>Mark completed</Button>
                      )}
                      {project.status === 'completed' && (
                        <Button type="button" variant="outline" className="min-h-11" disabled={statusBusy}
                          onClick={() => void setStatus('active', 'Reopened the project.')}>Reopen</Button>
                      )}
                      {archived ? (
                        <Button type="button" variant="outline" className="min-h-11" disabled={statusBusy}
                          onClick={() => void setStatus('active', 'Restored the project.')}>Restore</Button>
                      ) : (
                        <Button type="button" variant="outline" className="min-h-11" disabled={statusBusy}
                          onClick={() => void setStatus('archived', 'Archived the project.')}>Archive</Button>
                      )}
                    </div>
                  )}
                </div>
              </CardHeader>
              <CardContent>
                {editing && data.can_manage && !archived ? (
                  <ProjectForm project={project} options={data.options}
                    hasH2bLayer={project.regimes.some((regime) => regime.regime_key === 'guam_h2b_ccpwr')}
                    submitLabel="Save project" onSubmit={save} onCancel={() => setEditing(false)} />
                ) : (
                  <ProjectSummary project={project} />
                )}
              </CardContent>
            </Card>

            <RegimesCard companyId={companyId} project={project} options={data.options}
              canManage={data.can_manage && !archived} onChanged={reload} />

            <WageDeterminationsCard companyId={companyId} project={project} canManage={data.can_manage && !archived}
              onChanged={(done) => reload(done)} />

            {data.portal_exports_on && (
              <PortalExportCard companyId={companyId} projectId={project.id} canEdit={!archived}
                onSaved={(done) => notify({ tone: 'success', message: done })} />
            )}
          </>
        )}
      </div>
    </div>
  );
}

function Fact({ label, value }: { label: string; value: string | null | undefined }) {
  return (
    <div className="min-w-0 [overflow-wrap:anywhere]">
      <dt className="text-xs font-medium text-neutral-600">{label}</dt>
      <dd className="text-sm text-neutral-950">{value || '—'}</dd>
    </div>
  );
}

function ProjectSummary({ project }: { project: CertifiedPayrollProjectRecord }) {
  const sub = project.contractor_role === 'subcontractor';
  return (
    <dl className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
      <Fact label="Your role" value={contractorRoleLabels[project.contractor_role]} />
      <Fact label="Contract number" value={project.contract_number} />
      {sub && <Fact label="Subcontract number" value={project.subcontract_number} />}
      <Fact label="Prime contractor" value={project.prime_contractor_name} />
      <Fact label="Contracting agency" value={project.contracting_agency_name} />
      <Fact label="Location" value={project.project_location} />
      <Fact label="Clock-in job site" value={project.timekeeping_site_name} />
      <Fact label="Start date" value={formatDate(project.starts_on)} />
      <Fact label="Prime contract completed" value={formatDate(project.prime_contract_completed_on)} />
      {sub && <Fact label="Subcontract completed" value={formatDate(project.subcontract_completed_on)} />}
      <Fact label="Overtime rate floor" value={weightedOtFloorLabels[project.weighted_ot_floor_mode]} />
      <Fact label="Cash in lieu of fringes, for overtime" value={excessCashLabels[project.excess_cash_fringe_ot_treatment]} />
      <Fact label="Overtime follows CWHSSA" value={boolLabel(project.cwhssa_applicable)} />
      <Fact label="How reports are submitted" value={submissionChannelLabels[project.submission_channel]} />
      <Fact label="“No Work Performed” reports" value={boolLabel(project.requires_no_work_reports)} />
      <Fact label="Next payroll number" value={String(project.next_payroll_sequence_number)} />
      {project.regimes.some((regime) => regime.regime_key === 'guam_h2b_ccpwr') && (
        <Fact label="H-2B wage counts toward fringes" value={boolLabel(project.ccpwr_offsets_fringe)} />
      )}
    </dl>
  );
}

function RegimesCard({ companyId, project, options, canManage, onChanged }: {
  companyId: number;
  project: CertifiedPayrollProjectRecord;
  options: CertifiedPayrollOptions;
  canManage: boolean;
  onChanged: (done?: string) => void;
}) {
  const { notify } = useFeedback();
  const [adding, setAdding] = useState(false);
  const [removingId, setRemovingId] = useState<number | null>(null);

  async function remove(regime: CertifiedPayrollRegime) {
    if (removingId !== null) return;
    setRemovingId(regime.id);
    try {
      await certifiedPayrollApi.removeRegime(companyId, project.id, regime.id);
      onChanged(`Removed ${regime.regime_label}.`);
    } catch (problem) {
      notify({ tone: 'error', message: message(problem, 'The layer could not be removed.') });
    } finally {
      setRemovingId(null);
    }
  }

  return (
    <Card>
      <CardHeader>
        <div className="flex flex-wrap items-center justify-between gap-2">
          <CardTitle>Wage regimes</CardTitle>
          {canManage && !adding && <Button type="button" className="min-h-11" onClick={() => setAdding(true)}>Add regime</Button>}
        </div>
        <p className="text-sm text-neutral-600">
          A project can follow one rule set, several at once, or none. When several apply, each is checked separately and the worker is paid at least what every one requires.
        </p>
      </CardHeader>
      <CardContent className="space-y-4">
        {adding && canManage && (
          <AddRegimeForm companyId={companyId} projectId={project.id} options={options}
            onSaved={(label) => { setAdding(false); onChanged(`Added ${label}.`); }} onCancel={() => setAdding(false)} />
        )}
        {project.regimes.length === 0 ? (
          <p className="text-sm text-neutral-600">No regimes. Work on this project is paid as ordinary private work.</p>
        ) : (
          <ul className="divide-y divide-neutral-200">
            {project.regimes.map((regime) => (
              <RegimeRow key={regime.id} companyId={companyId} projectId={project.id} regime={regime}
                ccpwrOffsetsFringe={project.ccpwr_offsets_fringe}
                option={options.regimes.find((candidate) => candidate.key === regime.regime_key)}
                canManage={canManage} removing={removingId !== null} onChanged={onChanged} onRemove={() => void remove(regime)} />
            ))}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}

function RegimeRow({ companyId, projectId, regime, ccpwrOffsetsFringe, option, canManage, removing, onChanged, onRemove }: {
  companyId: number;
  projectId: number;
  regime: CertifiedPayrollRegime;
  ccpwrOffsetsFringe: boolean;
  option: CertifiedPayrollOptions['regimes'][number] | undefined;
  canManage: boolean;
  removing: boolean;
  onChanged: (done?: string) => void;
  onRemove: () => void;
}) {
  const [ending, setEnding] = useState(false);
  const [endsOn, setEndsOn] = useState(regime.ends_on ?? '');
  // A layer with a wage determination can't be removed, and its dates can't leave one uncovered.
  const hasDeterminations = regime.wage_determination_count > 0;
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);

  async function saveEnd(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      await certifiedPayrollApi.updateRegime(companyId, projectId, regime.id, { ends_on: endsOn || null });
      setEnding(false);
      onChanged(`Updated ${regime.regime_label}.`);
    } catch (problem) {
      setError(message(problem, 'The end date could not be saved.'));
    } finally {
      setSaving(false);
    }
  }

  return (
    <li className="space-y-2 py-3">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0 max-w-full space-y-1 [overflow-wrap:anywhere]">
          <h3 className="font-medium text-neutral-950">{regime.regime_label}</h3>
          <p className="text-sm text-neutral-600">
            From {formatDate(regime.effective_on)}{regime.ends_on ? ` to ${formatDate(regime.ends_on)}` : ', no end date'}
          </p>
          {option?.requires_weekly_pay === true && <p className="text-sm text-neutral-600">Requires weekly pay.</p>}
          {option?.requires_weekly_pay === false && <p className="text-sm text-neutral-600">Biweekly or semimonthly pay is allowed.</p>}
          {regime.regime_key === 'guam_h2b_ccpwr' ? (
            <p className="text-sm text-neutral-600">
              {ccpwrOffsetsFringe
                ? 'Cash paid because of the H-2B wage counts toward wage-determination fringes on this project.'
                : 'Cash paid because of the H-2B wage does not count toward wage-determination fringes on this project.'}
            </p>
          ) : option?.excess_cash_offsets_fringe_allowed === false && (
            <p className="text-sm text-neutral-600">Extra cash wages can’t be counted toward this regime’s fringe.</p>
          )}
          {regime.paid_holidays_per_year_required > 0 && (
            <p className="text-sm text-neutral-600">{regime.paid_holidays_per_year_required} paid holidays a year required.</p>
          )}
          {hasDeterminations && (
            <p className="text-sm text-neutral-600">
              Has {regime.wage_determination_count} wage determination {regime.wage_determination_count === 1 ? 'revision' : 'revisions'}, so it can’t be removed.
              Its dates can change only while they still cover every revision.
            </p>
          )}
        </div>
        {canManage && !ending && (
          <div className="flex flex-wrap gap-2">
            <Button type="button" variant="outline" className="min-h-11" onClick={() => setEnding(true)}
              aria-label={`Set end date for ${regime.regime_label}`}>End date</Button>
            <Button type="button" variant="outline" className="min-h-11" onClick={onRemove} disabled={removing || hasDeterminations}
              aria-label={`Remove ${regime.regime_label}`}>Remove</Button>
          </div>
        )}
      </div>
      {ending && (
        <form onSubmit={(event) => void saveEnd(event)} className="space-y-2" aria-label={`End date for ${regime.regime_label}`}>
          {error && <Alert tone="error">{error}</Alert>}
          <Input label="Ends on" type="date" value={endsOn} onChange={(event) => setEndsOn(event.target.value)}
            helperText="Leave blank if it has no end date. It can’t end before a wage determination revision on this layer starts or ends. Remove only a layer added by mistake; once something refers to it, set an end date instead." />
          <div className="flex flex-wrap gap-2">
            <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Saving…' : 'Save end date'}</Button>
            <Button type="button" variant="outline" className="min-h-11" onClick={() => setEnding(false)} disabled={saving}>Cancel</Button>
          </div>
        </form>
      )}
    </li>
  );
}

function AddRegimeForm({ companyId, projectId, options, onSaved, onCancel }: {
  companyId: number;
  projectId: number;
  options: CertifiedPayrollOptions;
  onSaved: (label: string) => void;
  onCancel: () => void;
}) {
  const [regimeKey, setRegimeKey] = useState<CertifiedPayrollRegimeKey>(options.regimes[0]?.key ?? 'federal_dbra');
  const [effectiveOn, setEffectiveOn] = useState('');
  const [endsOn, setEndsOn] = useState('');
  const [holidays, setHolidays] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const defaultHolidays = options.regimes.find((candidate) => candidate.key === regimeKey)?.paid_holidays_per_year ?? 0;

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      const { regime } = await certifiedPayrollApi.addRegime(companyId, projectId, {
        regime_key: regimeKey, effective_on: effectiveOn, ends_on: endsOn || null,
        ...(defaultHolidays > 0 && holidays !== '' ? { paid_holidays_per_year_required: Number(holidays) } : {}),
      });
      onSaved(regime.regime_label);
    } catch (problem) {
      setError(message(problem, 'The regime could not be added.'));
      setSaving(false);
    }
  }

  return (
    <form onSubmit={(event) => void submit(event)} className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4" aria-label="Add regime">
      {error && <Alert tone="error">{error}</Alert>}
      <div className="grid gap-3 sm:grid-cols-3">
        <Select label="Regime" value={regimeKey} onChange={(event) => setRegimeKey(event.target.value as CertifiedPayrollRegimeKey)}>
          {options.regimes.map((regime) => <option key={regime.key} value={regime.key}>{regime.label}</option>)}
        </Select>
        <Input label="Applies from" type="date" required value={effectiveOn} onChange={(event) => setEffectiveOn(event.target.value)} />
        <Input label="Applies until (optional)" type="date" value={endsOn} onChange={(event) => setEndsOn(event.target.value)} />
        {defaultHolidays > 0 && (
          <Input label="Paid holidays a year required" type="number" min={0} max={366} step={1} value={holidays}
            placeholder={String(defaultHolidays)} onChange={(event) => setHolidays(event.target.value)}
            helperText="Leave blank to use the number the rule library sets for the date this layer starts." />
        )}
      </div>
      <div className="flex flex-wrap gap-2">
        <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Saving…' : 'Add regime'}</Button>
        <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={saving}>Cancel</Button>
      </div>
    </form>
  );
}
