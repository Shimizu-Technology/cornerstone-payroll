import { useEffect, useRef, useState, type ReactNode } from 'react';
import { useSearchParams } from 'react-router';
import { Info, LockKeyhole } from 'lucide-react';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { useAuth } from '@/contexts/AuthContext';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import {
  ENFORCEMENT_LABELS, moduleLabel, platformEntitlementsApi,
  type OrganizationEntitlement, type PlatformCatalog,
} from '@/services/platform-entitlements';
import type { OrganizationPanelProps } from './access';
import { CapacityMeters } from './CapacityMeters';
import { ChangeOrganizationPackage } from './ChangeOrganizationPackage';
import { ManagedCompaniesTable } from './ManagedCompaniesTable';
import { ORGANIZATION_ADDON_KEYS, impliedBy } from './packageModules';

type LoadState = { entitlement: OrganizationEntitlement } | { error: string; retry: boolean } | null;

/** A refused read in plain English, and whether trying again could help. */
function loadFailure(problem: unknown): { error: string; retry: boolean } {
  if (problem instanceof ApiError) {
    if (problem.status === 401) return { error: 'Your sign-in has ended. Sign in again to see the organization package.', retry: false };
    if (problem.status === 403 || problem.status === 404) {
      return { error: 'This organization’s package isn’t available to your login. An organization admin or platform administrator can review it.', retry: false };
    }
    if (problem.status === 409 && problem.message) return { error: problem.message, retry: true };
    if (problem.status === 429) return { error: 'Too many tries in a short time. Wait a minute, then try again.', retry: true };
  }
  return { error: 'The organization package could not be loaded. Check your connection and try again.', retry: true };
}

export function OrganizationPackagePanel({ access }: OrganizationPanelProps) {
  const { organizationId } = access;
  const [attempt, setAttempt] = useState(0);
  const [catalog, setCatalog] = useState<PlatformCatalog | null>(null);
  const [state, setState] = useState<LoadState>(null);
  // A support view is refused by the API; the page notice explains it.
  const readable = access.lock?.kind !== 'view_as' && access.role !== 'other';

  useEffect(() => {
    if (!readable) return;
    const controller = new AbortController();
    void platformEntitlementsApi.catalog(controller.signal)
      .then((data) => { if (!controller.signal.aborted) setCatalog(data); })
      .catch(() => { /* Labels fall back to the built-in names. */ });
    return () => controller.abort();
  }, [readable]);

  useEffect(() => {
    if (!readable) return;
    const controller = new AbortController();
    platformEntitlementsApi.organization(organizationId, controller.signal).then(
      (entitlement) => { if (!controller.signal.aborted) setState({ entitlement }); },
      (problem: unknown) => { if (!controller.signal.aborted) setState(loadFailure(problem)); },
    );
    return () => controller.abort();
  }, [organizationId, readable, attempt]);

  if (!readable) {
    return <Alert tone="info">{access.lock?.kind === 'view_as'
      ? 'The organization package isn’t available in a support view. End the support view to review it.'
      : 'The organization package is for organization admins, admins and platform administrators. Ask one of them if you need to know what the firm includes.'}</Alert>;
  }
  if (!state) return <WorkspaceLoader label="Loading organization package" />;
  if ('error' in state) {
    return <div className="space-y-3">
      <Alert tone={state.retry ? 'error' : 'info'} role="alert">{state.error}</Alert>
      {state.retry && <Button variant="outline" onClick={() => { setState(null); setAttempt((value) => value + 1); }}>Try again</Button>}
    </div>;
  }
  return <PackageView access={access} entitlement={state.entitlement} catalog={catalog}
    onSaved={(entitlement) => setState({ entitlement })} />;
}

function PackageView({ access, entitlement, catalog, onSaved }: OrganizationPanelProps & {
  entitlement: OrganizationEntitlement; catalog: PlatformCatalog | null; onSaved: (entitlement: OrganizationEntitlement) => void;
}) {
  const { refreshUser } = useAuth();
  const [params, setParams] = useSearchParams();
  const changing = access.canEditPackage && params.get('view') === 'change';
  const [saved, setSaved] = useState('');
  const savedRef = useRef<HTMLDivElement>(null);

  function selectView(next: 'overview' | 'change') {
    setParams((current) => {
      const updated = new URLSearchParams(current);
      if (next === 'change') updated.set('view', 'change'); else updated.delete('view');
      return updated;
    });
  }

  return (
    <div className="space-y-5">
      <div ref={savedRef} tabIndex={-1} className="outline-none">
        {saved && <Alert tone="success" role="status">{saved}</Alert>}
      </div>
      {changing
        ? <ChangeOrganizationPackage organizationId={access.organizationId} userId={access.userId} entitlement={entitlement} catalog={catalog}
          onCancel={() => selectView('overview')}
          onSaved={(next, turnedOff) => {
            onSaved(next);
            setSaved(turnedOff > 0
              ? `Organization package saved. ${turnedOff} ${turnedOff === 1 ? 'item was' : 'items were'} turned off; their records are kept.`
              : 'Organization package saved. Nothing was turned on or off.');
            selectView('overview');
            void refreshUser().catch(() => undefined);
            requestAnimationFrame(() => savedRef.current?.focus());
          }} />
        : <PackageOverview access={access} entitlement={entitlement} catalog={catalog}
          onChange={() => { setSaved(''); selectView('change'); }} />}
    </div>
  );
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="min-w-0">
      <dt className="text-xs font-semibold text-neutral-600">{label}</dt>
      <dd className="mt-1.5 flex min-h-7 flex-wrap items-center gap-1.5">{children}</dd>
    </div>
  );
}

function PackageOverview({ access, entitlement, catalog, onChange }: OrganizationPanelProps & {
  entitlement: OrganizationEntitlement; catalog: PlatformCatalog | null; onChange: () => void;
}) {
  const enforced = entitlement.enforcement_mode === 'enforced';
  const description = (key: string) => catalog?.modules.modules.find((item) => item.key === key)?.description;
  const addons = catalog?.plans.organization_addons.length
    ? catalog.plans.organization_addons.map((addon) => addon.key)
    : ORGANIZATION_ADDON_KEYS;

  return (
    <>
      <Card>
        <CardHeader className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <CardTitle>Organization package</CardTitle>
          {access.canEditPackage && <Button variant="outline" onClick={onChange}>Change package</Button>}
        </CardHeader>
        <CardContent className="space-y-4">
          <dl className="grid gap-4 sm:grid-cols-2">
            <Fact label="Package enforcement">
              <Badge variant={enforced ? 'default' : 'outline'}>
                {enforced && <LockKeyhole aria-hidden="true" className="mr-1 h-3 w-3" />}
                {ENFORCEMENT_LABELS[entitlement.enforcement_mode]}
              </Badge>
            </Fact>
            <Fact label="In effect since · Guam (ChST)">
              <span className="text-sm text-neutral-800">{entitlement.effective_on ? formatDate(entitlement.effective_on) : 'No package assigned yet'}</span>
            </Fact>
          </dl>
          {entitlement.legacy
            ? <Alert tone="info">
              This organization doesn’t have a package yet, so it’s advisory: firm modules and staff seats aren’t blocked. A client limit set for the organization still applies.
              {access.canEditPackage ? ' Choose Change package to assign one.' : ' A platform administrator can assign one.'}
            </Alert>
            : <p className="text-sm leading-6 text-neutral-700">
              {enforced
                ? 'Enforced: firm modules outside the package can’t be turned on, and the limits below block new clients and new billable staff.'
                : 'Advisory: firm modules outside the package still work, and staff seat limits are shown but don’t block anyone. The client limit still applies: once it’s reached, no more live payroll clients can be added or reactivated.'}
            </p>}
          <section aria-label="Firm modules">
            <h3 className="text-sm font-semibold text-neutral-950">Firm modules</h3>
            <ul className="mt-2 divide-y divide-neutral-200 rounded-xl border border-neutral-200">
              {addons.map((key) => {
                const enabled = entitlement.enabled_module_keys.includes(key);
                const includedBy = impliedBy(key, entitlement.enabled_module_keys, catalog);
                const included = enabled || entitlement.module_keys.includes(key);
                return (
                  <li key={key} className="flex flex-col gap-1.5 p-3 sm:flex-row sm:items-start sm:justify-between">
                    <div className="min-w-0">
                      <p className="text-sm font-medium text-neutral-950">{moduleLabel(key, catalog)}</p>
                      {description(key) && <p className="mt-0.5 text-sm text-neutral-600">{description(key)}</p>}
                    </div>
                    <span className="flex-none">
                      {enabled ? <Badge variant="success">Included</Badge>
                        : included ? <Badge variant="info">{includedBy.length ? `Included with ${includedBy.map((item) => moduleLabel(item, catalog)).join(' and ')}` : 'Included'}</Badge>
                          : <Badge variant="outline">Not included</Badge>}
                    </span>
                  </li>
                );
              })}
            </ul>
          </section>
          {!access.canEditPackage && (
            <p className="flex gap-2 text-sm leading-6 text-neutral-600">
              <Info aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
              {access.lock
                ? 'Organization changes are turned off right now; the notice at the top of the page says why.'
                : 'Only a platform administrator can change the organization’s package. Ask one if the firm needs a different add-on or limit.'}
            </p>
          )}
        </CardContent>
      </Card>

      <CapacityMeters capacity={entitlement.capacity} enforced={enforced} />
      <ManagedCompaniesTable companies={entitlement.companies} catalog={catalog} />
    </>
  );
}
