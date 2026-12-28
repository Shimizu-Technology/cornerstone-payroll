import { useEffect, useState } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { useAuth } from '@/contexts/AuthContext';
import {
  certifiedPayrollApi,
  isCertifiedPayrollOff,
  type CertifiedPayrollProjectInput,
  type CertifiedPayrollProjectRecord,
  type CertifiedPayrollProjectsResponse,
} from '@/services/certified-payroll';
import { ProjectForm } from './ProjectForm';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';
import { CertifyingOfficialsCard } from './CertifyingOfficialsCard';
import { contractorRoleLabels, projectStatusLabels, projectStatusVariants } from './labels';

export function CertifiedPayrollProjects() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();

  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CertifiedPayrollProjectsResponse | null | undefined>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [creating, setCreating] = useState(false);

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    certifiedPayrollApi.listProjects(companyId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (isCertifiedPayrollOff(problem)) setData(null);
        else setError(problem instanceof Error && problem.message ? problem.message : 'Projects could not be loaded.');
      });
    return () => controller.abort();
  }, [companyId, attempt]);

  async function create(payload: CertifiedPayrollProjectInput) {
    const { project } = await certifiedPayrollApi.createProject(companyId, payload);
    notify({ tone: 'success', message: `Added ${project.name}.` });
    setCreating(false);
    setAttempt((value) => value + 1);
  }

  const current = data?.projects.filter((project) => project.status !== 'archived') ?? [];
  const archived = data?.projects.filter((project) => project.status === 'archived') ?? [];

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Certified payroll projects"
        description="The public-works contracts you report weekly payroll for, and the wage rules that apply to each."
      />
      <div className="mx-auto max-w-5xl space-y-4 px-4 pb-8 sm:px-6">
        <div className="flex flex-wrap gap-x-4">
          <Link to={`/companies/${companyId}/certified-payroll/classifications`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
            Classifications
          </Link>
          <Link to={`/companies/${companyId}/certified-payroll/deductions`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
            Deductions
          </Link>
          <Link to={`/companies/${companyId}/certified-payroll/hours`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
            Certified hours
          </Link>
          <Link to={`/companies/${companyId}/certified-payroll/reports`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
            Weekly reports
          </Link>
        </div>
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading projects…</p>}
        {data === null && <CertifiedPayrollOffState companyId={companyId} canOpenModules={!isClient} />}

        {data && (
          <>
            <Card>
              <CardHeader>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <CardTitle>Projects</CardTitle>
                  {data.can_manage && !creating && (
                    <Button type="button" className="min-h-11" onClick={() => setCreating(true)}>Add project</Button>
                  )}
                </div>
              </CardHeader>
              <CardContent className="space-y-4">
                {creating && data.can_manage && (
                  <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                    <ProjectForm project={null} options={data.options} hasH2bLayer={false} submitLabel="Add project"
                      onSubmit={create} onCancel={() => setCreating(false)} />
                  </div>
                )}
                {current.length === 0 ? (
                  <p className="text-sm text-neutral-600">No projects yet. Add one to start recording its wage determinations and rates.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200">
                    {current.map((project) => <ProjectRow key={project.id} companyId={companyId} project={project} />)}
                  </ul>
                )}
              </CardContent>
            </Card>

            <CertifyingOfficialsCard companyId={companyId} canManage={data.can_manage} />

            {archived.length > 0 && (
              <Card>
                <CardHeader><CardTitle>Archived projects</CardTitle></CardHeader>
                <CardContent>
                  <ul className="divide-y divide-neutral-200">
                    {archived.map((project) => <ProjectRow key={project.id} companyId={companyId} project={project} />)}
                  </ul>
                </CardContent>
              </Card>
            )}
          </>
        )}
      </div>
    </div>
  );
}

function ProjectRow({ companyId, project }: { companyId: number; project: CertifiedPayrollProjectRecord }) {
  return (
    <li className="py-3">
      <div className="min-w-0 max-w-full space-y-1 [overflow-wrap:anywhere]">
        <div className="flex flex-wrap items-center gap-2">
          <Link to={`/companies/${companyId}/certified-payroll/projects/${project.id}`} className="font-medium text-primary-700 underline">
            {project.name}
          </Link>
          <Badge variant="outline">{project.code}</Badge>
          <Badge variant={projectStatusVariants[project.status]}>{projectStatusLabels[project.status]}</Badge>
        </div>
        <p className="text-sm text-neutral-600">
          {contractorRoleLabels[project.contractor_role]}
          {project.timekeeping_site_name ? ` · Clock-in site: ${project.timekeeping_site_name}` : ''}
        </p>
        <p className="text-sm text-neutral-600">
          {project.regimes.length === 0
            ? 'No wage regimes yet, so this project is not covered by prevailing wage.'
            : project.regimes.map((regime) => regime.regime_label).filter((label, index, all) => all.indexOf(label) === index).join(' + ')}
        </p>
      </div>
    </li>
  );
}
