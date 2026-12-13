import { useEffect, useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { formatDate } from '@/lib/display-date';
import {
  certifiedPayrollApi,
  isCertifiedPayrollOff,
  type CertifiedPayrollProjectRecord,
  type CertifiedPayrollRegime,
  type WageDeterminationsResponse,
} from '@/services/certified-payroll';
import { WageDeterminationForm } from './WageDeterminationForm';
import { WageDeterminationRevision } from './WageDeterminationRevision';

interface Props {
  companyId: number;
  project: CertifiedPayrollProjectRecord;
  /** False while the project is archived. */
  canManage: boolean;
  /** Called after any change, so the page can refresh each layer's count. */
  onChanged: (done?: string) => void;
}

function layerSpan(regime: CertifiedPayrollRegime): string {
  return `From ${formatDate(regime.effective_on)}${regime.ends_on ? ` to ${formatDate(regime.ends_on)}` : ', no end date'}`;
}

/** Wage determination revisions and trade rates for each regime layer of a project (CP-0.4). */
export function WageDeterminationsCard({ companyId, project, canManage, onChanged }: Props) {
  const { notify } = useFeedback();
  // undefined while loading.
  const [data, setData] = useState<WageDeterminationsResponse | undefined>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [addingFor, setAddingFor] = useState<number | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    certifiedPayrollApi.listWageDeterminations(companyId, project.id, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        setError(isCertifiedPayrollOff(problem) ? 'Certified payroll is turned off for this company.'
          : problem instanceof Error && problem.message ? problem.message : 'The wage determinations could not be loaded.');
      });
    return () => controller.abort();
  }, [companyId, project.id, attempt]);

  function changed(done?: string) {
    if (done) notify({ tone: 'success', message: done });
    setAttempt((value) => value + 1);
    onChanged();
  }

  const layers = [...project.regimes].sort((a, b) => a.effective_on.localeCompare(b.effective_on) || a.id - b.id);
  const manage = canManage && data?.can_manage === true;

  return (
    <Card>
      <CardHeader>
        <CardTitle>Wage determinations and rates</CardTitle>
        <p className="text-sm text-neutral-600">
          Each regime layer is paid under the wage determination in force on the day worked. When a determination is modified, add the modification as its own revision with the
          date it takes effect. Earlier revisions and their rates stay as they were.
        </p>
      </CardHeader>
      <CardContent className="space-y-6">
        {error && <Alert tone="error">{error}</Alert>}
        {!data && !error && <p role="status" className="text-sm text-neutral-600">Loading wage determinations…</p>}
        {layers.length === 0 && <p className="text-sm text-neutral-600">Add a wage regime above, then add the wage determination it is paid under.</p>}

        {data && layers.map((layer) => {
          const revisions = data.wage_determinations.filter((wd) => wd.project_regime_id === layer.id);
          return (
            <section key={layer.id} className="space-y-2" aria-label={`${layer.regime_label} wage determinations`}>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div>
                  <h3 className="font-medium text-neutral-950">{layer.regime_label}</h3>
                  <p className="text-sm text-neutral-600">{layerSpan(layer)}</p>
                </div>
                {manage && layer.takes_wage_determination && addingFor !== layer.id && (
                  <Button type="button" className="min-h-11" onClick={() => setAddingFor(layer.id)}
                    aria-label={`Add a wage determination revision to ${layer.regime_label}`}>Add revision</Button>
                )}
              </div>
              {!layer.takes_wage_determination ? (
                <p className="text-sm text-neutral-600">
                  This layer takes its rates from the Guam H-2B prevailing wage schedule, which arrives in a later release, so it has no wage determination.
                </p>
              ) : (
                <>
                  {addingFor === layer.id && manage && (
                    <WageDeterminationForm submitLabel="Add revision" hasEarlierOpenRevision={revisions.some((wd) => wd.ends_on === null)}
                      onCancel={() => setAddingFor(null)}
                      onSubmit={async (payload) => {
                        await certifiedPayrollApi.createWageDetermination(companyId, project.id, { ...payload, project_regime_id: layer.id });
                        setAddingFor(null);
                        changed(`Added the wage determination revision to ${layer.regime_label}.`);
                      }} />
                  )}
                  {revisions.length === 0 ? (
                    <p className="text-sm text-neutral-600">No wage determination yet. Until one is added, no rates can be applied under this layer.</p>
                  ) : (
                    <ul className="divide-y divide-neutral-200">
                      {revisions.map((wd, index) => (
                        <WageDeterminationRevision key={wd.id} companyId={companyId} projectId={project.id} wageDetermination={wd}
                          classifications={data.classifications} canManage={manage} startOpen={index === revisions.length - 1} onChanged={changed} />
                      ))}
                    </ul>
                  )}
                </>
              )}
            </section>
          );
        })}
      </CardContent>
    </Card>
  );
}
